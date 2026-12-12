/// Files handed to DropDrawer at launch: Windows "Send to" and the
/// right-click entry start it as `dropdrawer_app.exe --add <path>...`.
List<String> filesFromLaunchArgs(List<String> args) {
  final files = <String>[];
  var adding = false;
  for (final arg in args) {
    if (arg == '--add') {
      adding = true;
    } else if (arg.startsWith('--')) {
      adding = false;
    } else if (adding && arg.isNotEmpty) {
      files.add(arg);
    }
  }
  return files;
}
