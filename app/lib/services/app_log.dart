import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'crash_reports.dart';

/// A small on-device log for errors and notable events. It never leaves the
/// device by itself: the user exports it from Preferences and decides whom to
/// send it to. Home folders, tokens and passwords are masked when written.
class AppLog {
  AppLog({
    required Directory directory,
    String? home,
    this.maxBytes = 512 * 1024,
    DateTime Function()? clock,
  })  : _directory = directory,
        _file = File('${directory.path}${Platform.pathSeparator}dropdrawer.log'),
        _home = home ?? Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'],
        _clock = clock ?? DateTime.now {
    directory.createSync(recursive: true);
  }

  /// The app-wide log, set up in `main`; `null` until then and in tests.
  static AppLog? instance;

  final Directory _directory;
  final File _file;
  final String? _home;

  /// The folder native code (the P2P core) writes its own logs into.
  String get directory => _directory.path;

  /// Native logs kept next to this one, included in reports.
  static const nativeLogs = ['p2p.log'];
  final DateTime Function() _clock;
  final int maxBytes;

  File get _previous => File('${_file.path}.1');

  void info(String message) => _write('INFO', message);

  void warn(String message) => _write('WARN', message);

  void error(Object error, StackTrace? stack, {String? context}) {
    final prefix = context == null ? '' : '$context: ';
    final trace = stack == null ? '' : '\n${_trimStack(stack)}';
    _write('ERROR', '$prefix$error$trace');
  }

  /// Both files, oldest first.
  String read() => _readPair(_file);

  static String _readPair(File file) {
    final buffer = StringBuffer();
    for (final f in [File('${file.path}.1'), file]) {
      try {
        if (f.existsSync()) buffer.write(f.readAsStringSync());
      } on FileSystemException {
        // A file being rotated right now is simply left out.
      }
    }
    return buffer.toString();
  }

  /// A plain-text report: device details, [details] from the app, then the log.
  String report(Map<String, String> details) {
    final buffer = StringBuffer('DropDrawer diagnostics\n')
      ..writeln('Created: ${_clock().toUtc().toIso8601String()}')
      ..writeln('OS: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}')
      ..writeln('Locale: ${ui.PlatformDispatcher.instance.locale.toLanguageTag()}')
      ..writeln('Dart: ${Platform.version.split(' ').first}');
    details.forEach((key, value) => buffer.writeln('$key: ${redact(value)}'));
    buffer
      ..writeln()
      ..writeln('---- log ----')
      ..write(_summary(read()));
    for (final name in nativeLogs) {
      final text = _readPair(File('${_directory.path}${Platform.pathSeparator}$name'));
      if (text.isEmpty) continue;
      buffer
        ..writeln()
        ..writeln('---- $name ----')
        ..write(_summary(text));
    }
    return buffer.toString();
  }

  // Historical logs and exception text can contain arbitrary filenames,
  // credentials, and URLs. Export only recognized event metadata.
  static String _summary(String text) {
    final event = RegExp(
      r'^(?:\d{4}-\d{2}-\d{2}T[\d:.]+Z\s+)?(?:INFO|WARN|ERROR|PANIC)\b'
      r'(?: (?:started|flutter|uncaught|p2p|transfer|websocket|relay|download|upload)\b)?',
      multiLine: true,
    );
    return event.allMatches(text).map((m) => '${m[0]}\n').join();
  }

  /// Masks the home folder, bearer tokens and secret-looking query values.
  String redact(String text) {
    var out = text;
    final home = _home;
    if (home != null && home.length > 1) out = out.replaceAll(home, '~');
    out = out.replaceAllMapped(
      RegExp(r'(Bearer\s+)[A-Za-z0-9._~+/=-]+', caseSensitive: false),
      (m) => '${m[1]}<redacted>',
    );
    out = out.replaceAllMapped(
      RegExp(r'((?:token|password|passcode|secret|code|key)=)[^&\s"]+', caseSensitive: false),
      (m) => '${m[1]}<redacted>',
    );
    return out;
  }

  void _write(String level, String message) {
    final line = '${_clock().toUtc().toIso8601String()} $level ${redact(message)}\n';
    try {
      if (_file.existsSync() && _file.lengthSync() + line.length > maxBytes) {
        if (_previous.existsSync()) _previous.deleteSync();
        _file.renameSync(_previous.path);
      }
      _file.writeAsStringSync(line, mode: FileMode.append, flush: level == 'ERROR');
    } catch (e) {
      // Logging must never break the app; the console still has the message.
      debugPrint('app log unavailable: $e');
    }
  }

  static String _trimStack(StackTrace stack) =>
      stack.toString().split('\n').where((l) => l.trim().isNotEmpty).take(30).join('\n');

  /// Records uncaught Flutter and platform errors, keeping the default handling.
  void installErrorHooks() {
    final previousFlutter = FlutterError.onError;
    FlutterError.onError = (details) {
      CrashReports.capture(CrashSource.flutter);
      error(details.exception, details.stack, context: 'flutter');
      (previousFlutter ?? FlutterError.presentError)(details);
    };
    final previousPlatform = ui.PlatformDispatcher.instance.onError;
    ui.PlatformDispatcher.instance.onError = (e, stack) {
      CrashReports.capture(CrashSource.uncaught);
      error(e, stack, context: 'uncaught');
      return previousPlatform?.call(e, stack) ?? false;
    };
  }
}
