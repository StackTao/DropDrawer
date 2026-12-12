import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

/// Watches the clipboard on desktop and relays newly copied text, and writes
/// text copied on another device. Text that arrived from elsewhere is never
/// sent back, and what was on the clipboard before syncing started stays put.
class ClipboardSync {
  /// Matches the server limit; larger text belongs in the drawer.
  static const maxBytes = 64 * 1024;

  ClipboardSync({
    required this.read,
    required this.write,
    required this.send,
    this.interval = const Duration(milliseconds: 800),
  });

  /// Writes the system clipboard; reads through [readText], which on desktop
  /// is the runner's reader that skips password-manager content.
  factory ClipboardSync.system({
    required Future<String?> Function() readText,
    required void Function(String text) send,
  }) => ClipboardSync(
    read: readText,
    write: (text) => Clipboard.setData(ClipboardData(text: text)),
    send: send,
  );

  final Future<String?> Function() read;
  final Future<void> Function(String text) write;
  final void Function(String text) send;
  final Duration interval;

  Timer? _timer;
  bool _primed = false;
  bool _busy = false;
  String? _last;

  bool get running => _timer != null;

  void start() {
    _timer ??= Timer.periodic(interval, (_) => unawaited(poll()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _primed = false;
    _last = null;
  }

  /// Reads the clipboard once; sends it if it changed since the last read.
  Future<void> poll() async {
    if (_busy) return;
    _busy = true;
    try {
      final text = await read();
      if (!_primed) {
        // Whatever was there before syncing started stays put.
        _primed = true;
        _last = text;
        return;
      }
      // Null: unchanged, no text, or marked secret by a password manager.
      if (text == null || text == _last) return;
      _last = text;
      if (text.isEmpty || utf8.encode(text).length > maxBytes) return;
      send(text);
    } catch (_) {
      // The clipboard can be briefly locked by another app; try next tick.
    } finally {
      _busy = false;
    }
  }

  Future<void> receive(String text) async {
    _last = text;
    _primed = true;
    await write(text);
  }
}
