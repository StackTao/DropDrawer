import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final direct in [false, true]) {
    test(
      'upload waits for the ${direct ? 'direct upload confirmation' : 'storage response'}',
      () async {
        const deadline = Duration(seconds: 5);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final dir = await Directory.systemTemp.createTemp('dropdrawer-upload-');
        final acknowledge = Completer<void>();
        final bodyReceived = Completer<int>();
        final waiting = Completer<void>();
        final baseUrl = 'http://127.0.0.1:${server.port}';
        var completed = false;
        final file = File('${dir.path}/sample.bin');
        const size = 256 * 1024;
        try {
          await file.writeAsBytes(List.filled(size, 42));
          server.listen((request) async {
            final response = request.response;
            final count = await request.fold<int>(
              0,
              (n, bytes) => n + bytes.length,
            );
            switch (request.uri.path) {
              case '/api/drawer/items/item/upload-plan':
                response.write(
                  jsonEncode({
                    'strategy': direct
                        ? 'direct_presigned_put'
                        : 'server_stream_put',
                    'url': direct
                        ? '$baseUrl/storage-upload'
                        : '/storage-upload',
                    'storage_backend_id': 'drive',
                    'remote_key': 'file',
                  }),
                );
              case '/storage-upload':
                bodyReceived.complete(count);
                if (!direct) {
                  await acknowledge.future;
                  response.write(_confirmedItem);
                }
              case '/api/drawer/items/item/confirm-upload':
                await acknowledge.future;
                response.write(_confirmedItem);
              default:
                response.statusCode = HttpStatus.notFound;
            }
            await response.close();
          });

          final result = ApiClient(baseUrl: baseUrl)
              .uploadItemFile(
                itemId: 'item',
                file: file,
                onProgress: (sent, total) => expect(sent, lessThan(total)),
                onAwaitingConfirmation: waiting.complete,
              )
              .then((item) {
                completed = true;
                return item;
              });
          final confirmed = expectLater(
            result.then((item) => item.cloudReady).timeout(deadline),
            completion(isTrue),
          );

          await waiting.future.timeout(deadline);
          expect(await bodyReceived.future.timeout(deadline), size);
          expect(completed, isFalse);
          acknowledge.complete();
          await confirmed;
        } finally {
          if (!acknowledge.isCompleted) acknowledge.complete();
          await server.close(force: true);
          await dir.delete(recursive: true);
        }
      },
    );
  }

  test(
    'upload sends content_sha256 and short-circuits on already_cached',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dir = await Directory.systemTemp.createTemp('dropdrawer-dedup-');
      final baseUrl = 'http://127.0.0.1:${server.port}';
      final payload = utf8.encode('hello-dedup-world');
      final expectedHash = sha256.convert(payload).toString();
      final file = File('${dir.path}/sample.bin');
      Map<String, dynamic>? receivedPlanReq;
      var putCount = 0;

      try {
        await file.writeAsBytes(payload);
        server.listen((request) async {
          final body = await utf8.decoder.bind(request).join();
          final response = request.response;
          if (request.uri.path == '/api/drawer/items/item/upload-plan') {
            receivedPlanReq = jsonDecode(body) as Map<String, dynamic>;
            response.write(
              jsonEncode({
                'strategy': 'already_cached',
                'item': jsonDecode(_confirmedItem),
              }),
            );
          } else {
            putCount++;
            response.statusCode = HttpStatus.internalServerError;
          }
          await response.close();
        });

        final item = await ApiClient(baseUrl: baseUrl).uploadItemFile(
          itemId: 'item',
          file: file,
        );
        expect(item.cloudReady, isTrue);
        expect(item.id, 'item');
        expect(putCount, 0);
        expect(receivedPlanReq?['content_sha256'], expectedHash);
        expect(receivedPlanReq?['size'], payload.length);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'large upload above pre-hash threshold skips client SHA-256 and uploads directly',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dir = await Directory.systemTemp.createTemp('dropdrawer-large-');
      final baseUrl = 'http://127.0.0.1:${server.port}';
      final file = File('${dir.path}/big.bin');
      const size = 256 * 1024;
      Map<String, dynamic>? receivedPlanReq;
      var receivedBytes = 0;

      try {
        await file.writeAsBytes(List.filled(size, 7));
        server.listen((request) async {
          final response = request.response;
          if (request.uri.path == '/api/drawer/items/item/upload-plan') {
            final body = await utf8.decoder.bind(request).join();
            receivedPlanReq = jsonDecode(body) as Map<String, dynamic>;
            response.write(
              jsonEncode({
                'strategy': 'server_stream_put',
                'url': '/storage-upload',
                'storage_backend_id': 'drive',
              }),
            );
          } else if (request.uri.path == '/storage-upload') {
            receivedBytes = await request.fold<int>(0, (n, b) => n + b.length);
            response.write(_confirmedItem);
          }
          await response.close();
        });

        final item = await ApiClient(baseUrl: baseUrl).uploadItemFile(
          itemId: 'item',
          file: file,
          maxPrehashBytes: 64 * 1024,
        );
        expect(item.cloudReady, isTrue);
        expect(receivedPlanReq?['content_sha256'], isNull);
        expect(receivedPlanReq?['size'], size);
        expect(receivedBytes, size);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
  );

  test('cancels while the pre-hash isolate is starting', () async {
    final dir = await Directory.systemTemp.createTemp(
      'dropdrawer-cancel-start-',
    );
    try {
      final file = await File(
        '${dir.path}/sample.bin',
      ).writeAsString('hash me');
      final token = _CancelOnAttachToken();
      final upload = ApiClient(
        baseUrl: 'http://127.0.0.1:1',
      ).uploadItemFile(itemId: 'item', file: file, cancelToken: token);

      await expectLater(upload, throwsA(isA<TransferCancelledException>()));
      expect(token.isCancelled, isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test(
    'cancelling an upload aborts immediately during pre-hash or network wait',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dir = await Directory.systemTemp.createTemp('dropdrawer-cancel-');
      final baseUrl = 'http://127.0.0.1:${server.port}';
      final file = File('${dir.path}/large.bin');
      final stallPlan = Completer<void>();

      try {
        // 32 MiB file to ensure pre-hashing takes noticeable time if not killed.
        final chunk = List<int>.filled(1024 * 1024, 9);
        final sink = file.openWrite();
        for (var i = 0; i < 32; i++) {
          sink.add(chunk);
        }
        await sink.close();

        server.listen((request) async {
          await stallPlan.future;
          request.response.statusCode = HttpStatus.ok;
          await request.response.close();
        });

        final cancelToken = TransferCancelToken();
        final sw = Stopwatch()..start();
        final uploadFuture = ApiClient(baseUrl: baseUrl).uploadItemFile(
          itemId: 'item',
          file: file,
          cancelToken: cancelToken,
          maxPrehashBytes: 64 * 1024 * 1024,
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));
        cancelToken.cancel();

        await expectLater(
          uploadFuture.timeout(const Duration(seconds: 2)),
          throwsA(isA<TransferCancelledException>()),
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(1500));
      } finally {
        if (!stallPlan.isCompleted) stallPlan.complete();
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'early HTTP 413 error while streaming surfaces status code instead of reset',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dir = await Directory.systemTemp.createTemp('dropdrawer-413-');
      final baseUrl = 'http://127.0.0.1:${server.port}';
      final file = File('${dir.path}/rejected.bin');

      try {
        await file.writeAsBytes(List.filled(2 * 1024 * 1024, 3));
        server.listen((request) async {
          final response = request.response;
          if (request.uri.path == '/api/drawer/items/item/upload-plan') {
            await request.drain<void>();
            response.write(
              jsonEncode({
                'strategy': 'server_stream_put',
                'url': '/storage-upload',
                'storage_backend_id': 'drive',
              }),
            );
            await response.close();
          } else if (request.uri.path == '/storage-upload') {
            response.statusCode = HttpStatus.requestEntityTooLarge;
            response.write('proxy body limit exceeded');
            await response.close();
          }
        });

        await expectLater(
          ApiClient(
            baseUrl: baseUrl,
          ).uploadItemFile(itemId: 'item', file: file, maxPrehashBytes: 0),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              allOf(contains('413'), contains('proxy body limit exceeded')),
            ),
          ),
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
  );
}

final _confirmedItem = jsonEncode({
  'id': 'item',
  'user_id': 'user',
  'owner_device_id': 'device',
  'name': 'sample.bin',
  'cloud_ready': true,
});

class _CancelOnAttachToken extends TransferCancelToken {
  @override
  void attach(void Function() onCancel) {
    super.attach(onCancel);
    scheduleMicrotask(cancel);
  }
}
