// Keep the installed helper path stable while running a signed Mach-O snapshot.
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  char executable[PATH_MAX], runtime[PATH_MAX], snapshot[PATH_MAX];
  uint32_t size = sizeof(executable);
  if (_NSGetExecutablePath(executable, &size)) return 1;
  char *separator = strrchr(executable, '/');
  if (!separator) return 1;
  *separator = '\0';
  if (snprintf(runtime, PATH_MAX, "%s/dropdrawer-runtime", executable) >= PATH_MAX ||
      snprintf(snapshot, PATH_MAX, "%s/../Frameworks/dropdrawer-push.dylib", executable) >= PATH_MAX) {
    return 1;
  }
  char **args = calloc((size_t)argc + 2, sizeof(char *));
  if (!args) return 1;
  args[0] = runtime;
  args[1] = snapshot;
  for (int i = 1; i < argc; ++i) args[i + 1] = argv[i];
  execv(runtime, args);
  perror("dropdrawer-runtime");
  return 1;
}
