import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

enum TransferDirection { send, receive }

enum TransferPath {
  p2pDirect('p2p_direct'),
  p2pRelay('p2p_relay'),
  cloud('cloud');

  const TransferPath(this.wire);
  final String wire;
}

enum TransferOutcome { ok, failed, cancelled }

/// Sends anonymous transfer outcomes (path, result, size, duration) to the
/// user's own server so its operator can see how often P2P works. Never
/// includes file names, paths or error messages: errors become coarse codes.
class TransferReporter {
  TransferReporter({
    required this.send,
    DateTime Function()? clock,
    this.flushDelay = const Duration(seconds: 30),
  }) : _clock = clock ?? DateTime.now;

  /// Reports sent at once; matches the server's per-request limit.
  static const batchSize = 50;
  static const maxQueued = 200;

  /// Posts one batch to the server.
  final Future<void> Function(List<Map<String, dynamic>> batch) send;
  final DateTime Function() _clock;
  final Duration flushDelay;
  final Map<String, DateTime> _started = {};
  final List<Map<String, dynamic>> _queue = [];
  Timer? _timer;
  Future<void>? _inFlight;

  int get queued => _queue.length;

  /// Marks a transfer as started; later calls for the same key are ignored.
  void begin(String key) => _started.putIfAbsent(key, _clock);

  void finish({
    required String key,
    required TransferDirection direction,
    required TransferPath path,
    required TransferOutcome outcome,
    required int bytes,
    int? directBytes,
    int? relayBytes,
    Object? error,
  }) {
    final start = _started.remove(key);
    final duration = start == null ? Duration.zero : _clock().difference(start);
    _queue.add({
      'direction': direction.name,
      'path': path.wire,
      'outcome': outcome.name,
      'bytes': bytes < 0 ? 0 : bytes,
      'size_bucket': bytes < 1048576 ? 'lt_1m' : bytes < 104857600 ? 'lt_100m' : 'ge_100m',
      if (directBytes != null && relayBytes != null) ...{
        'direct_bytes': directBytes,
        'relay_bytes': relayBytes,
      },
      'duration_ms': duration.isNegative ? 0 : duration.inMilliseconds,
      if (outcome == TransferOutcome.failed && error != null) 'error': errorCode(error),
      'platform': Platform.operatingSystem,
    });
    if (_queue.length > maxQueued) _queue.removeRange(0, _queue.length - maxQueued);
    if (_queue.length >= batchSize) {
      unawaited(flush());
    } else {
      _timer ??= Timer(flushDelay, () => unawaited(flush()));
    }
  }

  /// Sends what is queued. Failed batches are dropped: the numbers are
  /// statistics, and an old server without the endpoint should not grow
  /// the queue.
  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    return _inFlight ??= _drain().whenComplete(() => _inFlight = null);
  }

  Future<void> _drain() async {
    while (_queue.isNotEmpty) {
      final count = _queue.length < batchSize ? _queue.length : batchSize;
      final batch = List<Map<String, dynamic>>.of(_queue.take(count));
      _queue.removeRange(0, count);
      try {
        await send(batch);
      } catch (e) {
        debugPrint('transfer report not sent: ${errorCode(e)}');
      }
    }
  }

  /// Forgets transfers in flight, e.g. after signing out.
  void reset() {
    _started.clear();
    _queue.clear();
    _timer?.cancel();
    _timer = null;
  }

  void dispose() => reset();

  /// A short snake_case code for an error, safe to send to the server.
  static String errorCode(Object error) {
    if (error is SocketException || error is HandshakeException) return 'network';
    if (error is TimeoutException) return 'timeout';
    if (error is FileSystemException) return 'file_system';
    final text = error.toString().toLowerCase();
    if (text.contains('timed out') || text.contains('timeout')) return 'timeout';
    if (text.contains('relay')) return 'relay';
    if (text.contains('connection') || text.contains('network') || text.contains('unreachable')) return 'network';
    if (text.contains('hash') || text.contains('mismatch')) return 'integrity';
    if (text.contains('space') || text.contains('disk')) return 'disk_full';
    if (text.contains('401') || text.contains('403') || text.contains('unauthorized') || text.contains('forbidden')) {
      return 'unauthorized';
    }
    return 'other';
  }
}
