import 'dart:io';

import 'package:dropdrawer_app/services/app_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('app_log_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  AppLog open({int maxBytes = 1 << 20}) => AppLog(
        directory: dir,
        home: '/Users/alice',
        maxBytes: maxBytes,
        clock: () => DateTime.utc(2026, 12, 12, 10),
      );

  test('writes timestamped lines and hides the home folder and secrets', () {
    final log = open();
    log.info('saved /Users/alice/Downloads/report.pdf');
    log.error(
      StateError('GET https://drawer.example/api/items?token=abc123 failed with Bearer eyJhbGciOi.x.y'),
      StackTrace.fromString('#0 main (/Users/alice/src/app.dart:1)'),
      context: 'download',
    );
    final text = log.read();
    expect(text, contains('2026-12-12T10:00:00.000Z INFO saved ~/Downloads/report.pdf'));
    expect(text, contains('ERROR download: Bad state: GET https://drawer.example/api/items?token=<redacted>'));
    expect(text, contains('Bearer <redacted>'));
    expect(text, contains('#0 main (~/src/app.dart:1)'));
    expect(text, isNot(contains('alice')));
    expect(text, isNot(contains('abc123')));
  });

  test('rotates into one previous file when the log grows too large', () {
    final log = open(maxBytes: 200);
    for (var i = 0; i < 20; i++) {
      log.info('line $i ${'x' * 20}');
    }
    final files = dir.listSync().whereType<File>().map((f) => f.uri.pathSegments.last).toSet();
    expect(files, {'dropdrawer.log', 'dropdrawer.log.1'});
    final text = log.read();
    expect(text, contains('line 19'));
    expect(text.indexOf('line 1'), lessThan(text.indexOf('line 19')), reason: 'older file comes first');
  });

  test('the report includes the P2P core log, masked the same way', () {
    final log = open();
    File('${dir.path}/p2p.log.1').writeAsStringSync('WARN relay warning\n');
    File('${dir.path}/p2p.log').writeAsStringSync('PANIC [tokio] at /Users/alice/x.rs token=zzz\n');
    final report = log.report(const {});
    expect(report, contains('---- p2p.log ----'));
    expect(report.indexOf('WARN relay'), lessThan(report.indexOf('PANIC')));
    expect(report, contains('PANIC'));
    expect(report, isNot(contains('x.rs')));
    expect(report, isNot(contains('zzz')));
  });

  test('a diagnostics report has a header and the log', () {
    final log = open();
    log.info('started');
    final report = log.report({'App version': '0.1.26', 'P2P': 'ready'});
    expect(report, startsWith('DropDrawer diagnostics'));
    expect(report, contains('App version: 0.1.26'));
    expect(report, contains('OS: ${Platform.operatingSystem}'));
    expect(report, contains('INFO started'));
  });
}
