#include "linux_update.h"

#include <ftw.h>
#include <glib/gstdio.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cstdio>
#include <string>
#include <vector>

namespace {

// <app folder>.old-<seconds>: the folder an update replaced.
constexpr char kOldInfix[] = ".old-";
// Where a folder update unpacks, next to the app folder.
constexpr char kStagingPrefix[] = ".dropdrawer-update-";
// Gives Dart time to receive "installing" before the app quits.
constexpr guint kQuitDelayMs = 300;

int RemoveEntry(const char* path, const struct stat*, int, struct FTW*) {
  return remove(path);
}

void RemoveTree(const std::string& path) {
  nftw(path.c_str(), RemoveEntry, 16, FTW_DEPTH | FTW_PHYS);
}

std::string ExecutablePath() {
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  return exe != nullptr ? std::string(exe) : std::string();
}

bool Writable(const std::string& path) {
  return g_access(path.c_str(), W_OK) == 0;
}

std::string Dirname(const std::string& path) {
  g_autofree gchar* dir = g_path_get_dirname(path.c_str());
  return std::string(dir);
}

std::string Basename(const std::string& path) {
  g_autofree gchar* base = g_path_get_basename(path.c_str());
  return std::string(base);
}

// An ELF file with the AppImage type 2 magic ("AI\2" at offset 8).
bool IsAppImage(const std::string& path) {
  FILE* file = fopen(path.c_str(), "rb");
  if (file == nullptr) return false;
  unsigned char head[11] = {};
  const size_t read = fread(head, 1, sizeof(head), file);
  fclose(file);
  return read == sizeof(head) && head[0] == 0x7f && head[1] == 'E' &&
         head[2] == 'L' && head[3] == 'F' && head[8] == 'A' && head[9] == 'I' &&
         head[10] == 0x02;
}

// Starts `target` once this process has exited (DropDrawer runs as a single
// instance, so the new one must not find the old one still running), then
// quits.
bool RelaunchAfterExit(const std::string& target, GApplication* application) {
  g_autofree gchar* pid = g_strdup_printf("%d", getpid());
  const gchar* argv[] = {
      "/bin/sh", "-c",
      "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec \"$2\"",
      "dropdrawer-relaunch", pid, target.c_str(), nullptr};
  g_autoptr(GError) error = nullptr;
  if (!g_spawn_async(nullptr, const_cast<gchar**>(argv), nullptr,
                     static_cast<GSpawnFlags>(0), nullptr, nullptr, nullptr,
                     &error)) {
    g_warning("Could not schedule the restart: %s", error->message);
    return false;
  }
  g_timeout_add(kQuitDelayMs, [](gpointer data) -> gboolean {
    g_application_quit(G_APPLICATION(data));
    g_object_unref(data);
    return G_SOURCE_REMOVE;
  }, g_object_ref(application));
  return true;
}

std::string InstallAppImage(const std::string& package, const std::string& target,
                            GApplication* application) {
  if (!IsAppImage(package)) return "unavailable";
  const std::string dir = Dirname(target);
  if (!Writable(dir) ||
      (g_file_test(target.c_str(), G_FILE_TEST_EXISTS) && !Writable(target))) {
    return "not_writable";
  }
  // Copy next to the target first: the download may be on another file
  // system, and only a rename in the same folder is atomic.
  std::string pattern = dir + "/." + Basename(target) + ".update-XXXXXX";
  std::vector<char> name(pattern.begin(), pattern.end());
  name.push_back('\0');
  const int fd = g_mkstemp(name.data());
  if (fd < 0) return "not_writable";
  close(fd);
  const std::string staged(name.data());
  g_autoptr(GFile) source = g_file_new_for_path(package.c_str());
  g_autoptr(GFile) destination = g_file_new_for_path(staged.c_str());
  g_autoptr(GError) error = nullptr;
  if (!g_file_copy(source, destination, G_FILE_COPY_OVERWRITE, nullptr, nullptr,
                   nullptr, &error) ||
      g_chmod(staged.c_str(), 0755) != 0 ||
      g_rename(staged.c_str(), target.c_str()) != 0) {
    g_unlink(staged.c_str());
    return "not_writable";
  }
  return RelaunchAfterExit(target, application) ? "installing" : "unavailable";
}

// The DropDrawer/ folder inside an unpacked DropDrawer-Linux-<arch>.tar.gz.
std::string FindUnpackedBundle(const std::string& staging) {
  g_autoptr(GDir) dir = g_dir_open(staging.c_str(), 0, nullptr);
  if (dir == nullptr) return std::string();
  std::string found;
  while (const gchar* entry = g_dir_read_name(dir)) {
    if (!g_str_has_prefix(entry, "DropDrawer-Linux-")) continue;
    const std::string bundle = staging + "/" + entry + "/DropDrawer";
    if (g_file_test((bundle + "/dropdrawer").c_str(), G_FILE_TEST_IS_EXECUTABLE) &&
        g_file_test((bundle + "/data/icudtl.dat").c_str(), G_FILE_TEST_IS_REGULAR)) {
      if (!found.empty()) return std::string();  // Ambiguous.
      found = bundle;
    }
  }
  return found;
}

std::string InstallBundle(const std::string& package, GApplication* application) {
  const std::string exe = ExecutablePath();
  if (exe.empty()) return "unavailable";
  const std::string bundle = Dirname(exe);
  const std::string parent = Dirname(bundle);
  if (!Writable(parent) || !Writable(bundle)) return "not_writable";

  std::string pattern = parent + "/" + kStagingPrefix + "XXXXXX";
  std::vector<char> name(pattern.begin(), pattern.end());
  name.push_back('\0');
  if (g_mkdtemp(name.data()) == nullptr) return "not_writable";
  const std::string staging(name.data());

  // GNU tar drops leading "/" and refuses "../" members, so nothing lands
  // outside the staging folder.
  const gchar* argv[] = {"tar", "--no-same-owner", "-xzf", package.c_str(),
                         "-C", staging.c_str(), nullptr};
  gint status = 0;
  g_autoptr(GError) error = nullptr;
  const bool unpacked =
      g_spawn_sync(nullptr, const_cast<gchar**>(argv), nullptr,
                   static_cast<GSpawnFlags>(G_SPAWN_SEARCH_PATH |
                                            G_SPAWN_STDOUT_TO_DEV_NULL |
                                            G_SPAWN_STDERR_TO_DEV_NULL),
                   nullptr, nullptr, nullptr, nullptr, &status, &error) &&
      WIFEXITED(status) && WEXITSTATUS(status) == 0;
  const std::string replacement = unpacked ? FindUnpackedBundle(staging) : "";
  if (replacement.empty()) {
    RemoveTree(staging);
    return "unavailable";
  }

  g_autofree gchar* stamp =
      g_strdup_printf("%" G_GINT64_FORMAT, g_get_real_time() / G_USEC_PER_SEC);
  const std::string old = bundle + kOldInfix + stamp;
  if (g_rename(bundle.c_str(), old.c_str()) != 0) {
    RemoveTree(staging);
    return "not_writable";
  }
  if (g_rename(replacement.c_str(), bundle.c_str()) != 0) {
    g_rename(old.c_str(), bundle.c_str());
    RemoveTree(staging);
    return "unavailable";
  }
  RemoveTree(staging);
  return RelaunchAfterExit(bundle + "/dropdrawer", application) ? "installing"
                                                                : "unavailable";
}

bool AllDigits(const char* text) {
  if (text == nullptr || *text == '\0') return false;
  for (const char* c = text; *c != '\0'; ++c) {
    if (!g_ascii_isdigit(*c)) return false;
  }
  return true;
}

}  // namespace

std::string linux_update_install(const std::string& package,
                                 GApplication* application) {
  if (!g_file_test(package.c_str(), G_FILE_TEST_IS_REGULAR)) return "unavailable";
  const gchar* appimage = g_getenv("APPIMAGE");
  if (appimage != nullptr && g_path_is_absolute(appimage)) {
    return InstallAppImage(package, appimage, application);
  }
  if (g_str_has_suffix(package.c_str(), ".tar.gz")) {
    return InstallBundle(package, application);
  }
  return "unavailable";
}

void linux_update_cleanup() {
  const gchar* appimage = g_getenv("APPIMAGE");
  if (appimage != nullptr && g_path_is_absolute(appimage)) {
    // A copy left behind by an update that failed half way.
    const std::string dir = Dirname(appimage);
    const std::string prefix = "." + Basename(appimage) + ".update-";
    g_autoptr(GDir) entries = g_dir_open(dir.c_str(), 0, nullptr);
    if (entries == nullptr) return;
    while (const gchar* entry = g_dir_read_name(entries)) {
      if (g_str_has_prefix(entry, prefix.c_str())) {
        g_unlink((dir + "/" + entry).c_str());
      }
    }
    return;
  }

  const std::string exe = ExecutablePath();
  if (exe.empty()) return;
  const std::string bundle = Dirname(exe);
  const std::string parent = Dirname(bundle);
  if (!Writable(parent)) return;
  const std::string old_prefix = Basename(bundle) + kOldInfix;
  g_autoptr(GDir) entries = g_dir_open(parent.c_str(), 0, nullptr);
  if (entries == nullptr) return;
  std::vector<std::string> stale;
  while (const gchar* entry = g_dir_read_name(entries)) {
    // Only exact leftovers: "<app folder>.old-<digits>" and the staging folders.
    if ((g_str_has_prefix(entry, old_prefix.c_str()) &&
         AllDigits(entry + old_prefix.size())) ||
        g_str_has_prefix(entry, kStagingPrefix)) {
      stale.push_back(parent + "/" + entry);
    }
  }
  for (const auto& path : stale) RemoveTree(path);
}
