import 'dart:io';

import 'package:dropdrawer_app/services/transfer_reporter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('TransferReporter', () {
    late List<List<Map<String, dynamic>>> sent;
    late DateTime now;
    late TransferReporter reporter;

    setUp(() {
      sent = [];
      now = DateTime(2026, 12, 12, 10);
      reporter = TransferReporter(
        send: (batch) async => sent.add(batch),
        clock: () => now,
        flushDelay: const Duration(hours: 1),
      );
    });

    tearDown(() => reporter.dispose());

    test('measures from the first event and batches on flush', () async {
      reporter.begin('t1');
      now = now.add(const Duration(milliseconds: 1500));
      reporter.begin('t1'); // later progress events keep the original start
      reporter.finish(
        key: 't1',
        direction: TransferDirection.receive,
        path: TransferPath.p2pRelay,
        outcome: TransferOutcome.ok,
        bytes: 4096,
      );
      expect(sent, isEmpty);
      await reporter.flush();
      expect(sent.single.single, {
        'direction': 'receive',
        'path': 'p2p_relay',
        'outcome': 'ok',
        'bytes': 4096,
        'size_bucket': 'lt_1m',
        'duration_ms': 1500,
        'platform': Platform.operatingSystem,
      });
      await reporter.flush();
      expect(sent, hasLength(1), reason: 'nothing left to send');
    });

    test('error messages become coarse codes without paths', () async {
      reporter.finish(
        key: 'x',
        direction: TransferDirection.send,
        path: TransferPath.cloud,
        outcome: TransferOutcome.failed,
        bytes: 0,
        error: const SocketException('Connection refused: /Users/alice/secret.pdf'),
      );
      reporter.finish(
        key: 'y',
        direction: TransferDirection.send,
        path: TransferPath.cloud,
        outcome: TransferOutcome.failed,
        bytes: 0,
        error: 'deadline: timed out after 30s',
      );
      await reporter.flush();
      expect(sent.single.map((r) => r['error']), ['network', 'timeout']);
      expect(sent.single.first['duration_ms'], 0);
    });

    test('a full batch is sent at once and the queue is bounded', () async {
      for (var i = 0; i < TransferReporter.batchSize; i++) {
        reporter.finish(key: '$i', direction: TransferDirection.send, path: TransferPath.p2pDirect,
            outcome: TransferOutcome.ok, bytes: 1);
      }
      await Future<void>.delayed(Duration.zero);
      expect(sent.single, hasLength(TransferReporter.batchSize));

      final failing = TransferReporter(send: (_) async => throw const HttpException('404'));
      for (var i = 0; i < TransferReporter.maxQueued + 10; i++) {
        failing.finish(key: '$i', direction: TransferDirection.send, path: TransferPath.cloud,
            outcome: TransferOutcome.cancelled, bytes: 0);
      }
      expect(failing.queued, lessThanOrEqualTo(TransferReporter.maxQueued));
      await failing.flush();
      expect(failing.queued, 0, reason: 'failed batches are dropped, not retried forever');
      failing.dispose();
    });
  });
}
