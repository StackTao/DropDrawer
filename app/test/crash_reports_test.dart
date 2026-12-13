import 'dart:convert';

import 'package:dropdrawer_app/services/crash_reports.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

void main() {
  test(
    'crash events drop free-form text, stack frames and server metadata',
    () {
      final source = SentryEvent(
        message: SentryMessage('p2p'),
        tags: {'name': 'private.pdf'},
        serverName: 'hidden.example',
        throwable: StateError('/Users/private/file'),
      );
      final clean = CrashReports.sanitized(source, '1.2.3');
      final text = jsonEncode(clean!.toJson());
      expect(text, contains('p2p'));
      expect(text, isNot(contains('private')));
      expect(text, isNot(contains('hidden.example')));
      expect(
        CrashReports.sanitized(
          SentryEvent(message: SentryMessage('private.pdf')),
          '1.2.3',
        ),
        isNull,
      );
    },
  );
}
