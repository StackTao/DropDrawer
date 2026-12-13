import 'dart:async';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

enum CrashSource { flutter, uncaught, p2p }

/// Only the app's error hooks produce events. Use the Dart transport of
/// sentry_flutter so native integrations cannot bypass our allowlist.
abstract final class CrashReports {
  static String? _requested;
  static bool _ready = false;
  static Future<void> _pending = Future.value();

  static void configure(String? dsn) {
    if (_requested == dsn) return;
    _requested = dsn;
    _ready = false;
    _pending = _pending
        .then((_) async {
          if (Sentry.isEnabled) await Sentry.close();
          final uri = dsn == null ? null : Uri.tryParse(dsn);
          if (uri == null ||
              uri.scheme != 'https' ||
              uri.host.isEmpty ||
              uri.userInfo.isEmpty ||
              uri.userInfo.contains(':') ||
              uri.hasQuery ||
              uri.hasFragment ||
              _requested != dsn) {
            return;
          }
          final version = (await PackageInfo.fromPlatform()).version;
          await Sentry.init((options) {
            options.dsn = dsn;
            options.sendDefaultPii = false;
            options.sendClientReports = false;
            for (final integration in options.integrations) {
              options.removeIntegration(integration);
            }
            options.beforeSend = (event, hint) {
              if (!_ready || _requested != dsn) return null;
              return sanitized(event, version);
            };
          });
          _ready = _requested == dsn;
        })
        .catchError((Object _) {
          _ready = false;
        });
  }

  static SentryEvent? sanitized(SentryEvent event, String version) {
    final name = event.message?.formatted;
    if (!CrashSource.values.any((source) => source.name == name)) return null;
    return SentryEvent(
      message: SentryMessage(name!),
      level: SentryLevel.fatal,
      release: version,
      tags: {'os': Platform.operatingSystem},
    );
  }

  static void capture(CrashSource source) {
    if (!_ready) return;
    unawaited(
      Sentry.captureEvent(
        SentryEvent(message: SentryMessage(source.name)),
      ).then<void>((_) {}, onError: (Object _) {}),
    );
  }
}
