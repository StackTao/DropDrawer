import 'dart:async';
import 'dart:io';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('cancelling while waiting for a download plan closes the pending request', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final started = Completer<void>();
    server.listen((req) => started.complete());
    final cancel = TransferCancelToken();
    final api = ApiClient(baseUrl: 'http://127.0.0.1:${server.port}');
    final plan = api.getDownloadPlan('item', requesterDeviceId: 'test', cancelToken: cancel);
    final result = expectLater(
      plan.timeout(const Duration(seconds: 3)),
      throwsA(isA<TransferCancelledException>()),
    );
    await started.future.timeout(const Duration(seconds: 2));
    cancel.cancel();
    await result;
  });

  for (final status in [HttpStatus.ok, HttpStatus.partialContent]) {
    test('cloud HTTP $status with a partial body preserves the destination', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) {
        req.response.statusCode = status;
        if (status == HttpStatus.partialContent) {
          req.response.headers.set('Content-Range', 'bytes 0-2/8');
        }
        req.response.write('abc');
        req.response.close();
      });
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      final dest = await File('${dir.path}/original').writeAsString('original');
      final url = 'http://127.0.0.1:${server.port}';
      final result = ApiClient(baseUrl: url).downloadFromCloud(
        cloud: CloudDownloadInfo(url: url, isDirectUrl: true, backendName: 'test'),
        destPath: dest.path,
        expectedSize: 8,
      );
      await expectLater(
        result,
        status == HttpStatus.ok ? throwsFormatException : throwsA(isA<HttpException>()),
      );
      expect(await dest.readAsString(), 'original');
      expect(await dir.list().length, 1);
    });
  }

  test('a cloud integrity failure preserves the original file', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) => req.response..write('different')..close());
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final dest = await File('${dir.path}/original').writeAsString('original');
    final url = 'http://127.0.0.1:${server.port}';
    final download = ApiClient(baseUrl: url).downloadFromCloud(
      cloud: CloudDownloadInfo(url: url, isDirectUrl: true, backendName: 'test', contentSha256: '0' * 64),
      destPath: dest.path,
    );
    await expectLater(download, throwsFormatException);
    expect(await dest.readAsString(), 'original');
    expect(await dir.list().length, 1);
  });

  test(
    'cancelling a cloud download preserves the existing destination',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dir = await Directory.systemTemp.createTemp('dropdrawer-cancel-');
      final dest = File('${dir.path}/file.bin');
      final finish = Completer<void>();
      try {
        await dest.writeAsString('original');
        server.listen((request) async {
          request.response.bufferOutput = false;
          request.response.add(List<int>.filled(8192, 42));
          await request.response.flush();
          await finish.future;
          await request.response.close();
        });
        final url = 'http://127.0.0.1:${server.port}';
        final token = TransferCancelToken();
        final download = ApiClient(baseUrl: url).downloadFromCloud(
          cloud: CloudDownloadInfo(
            url: url,
            isDirectUrl: true,
            backendName: 'test',
          ),
          destPath: dest.path,
          cancelToken: token,
          onProgress: (_, _) => token.cancel(),
        );
        await expectLater(
          download.timeout(const Duration(seconds: 5)),
          throwsA(isA<TransferCancelledException>()),
        );
        expect(await dest.readAsString(), 'original');
        expect(await dir.list().length, 1);
      } finally {
        finish.complete();
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'Windows preserves the destination when the staged file is locked',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dir = await Directory.systemTemp.createTemp('dropdrawer-replace-');
      final dest = File('${dir.path}/original.bin');
      final finish = Completer<void>();
      final kernel = DynamicLibrary.open('kernel32.dll');
      final open = kernel
          .lookupFunction<
            IntPtr Function(
              Pointer<Utf16>,
              Uint32,
              Uint32,
              Pointer<Void>,
              Uint32,
              Uint32,
              IntPtr,
            ),
            int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
          >('CreateFileW');
      final close = kernel
          .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
            'CloseHandle',
          );
      var handle = -1;
      try {
        await dest.writeAsString('original');
        server.listen((request) async {
          request.response.bufferOutput = false;
          request.response.add(List<int>.filled(16384, 42));
          await request.response.flush();
          await finish.future;
          await request.response.close();
        });
        final url = 'http://127.0.0.1:${server.port}';
        final download = ApiClient(baseUrl: url).downloadFromCloud(
          cloud: CloudDownloadInfo(
            url: url,
            isDirectUrl: true,
            backendName: 'test',
          ),
          destPath: dest.path,
        );
        // Let the receive loop open and write its staging file before denying rename.
        for (var i = 0; i < 200 && handle == -1; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          for (final subdir in dir.listSync().whereType<Directory>()) {
            final file = File('${subdir.path}/download.part');
            if (!await file.exists() || await file.length() == 0) continue;
            final path = file.path.toNativeUtf16();
            try {
              // Request GENERIC_READ: metadata-only handles do not enforce this share mode.
              handle = open(path, 0x80000000, 3, nullptr, 3, 0, 0);
            } finally {
              calloc.free(path);
            }
          }
        }
        final result = expectLater(
          download,
          throwsA(isA<FileSystemException>()),
        );
        finish.complete();
        expect(handle, isNot(-1));
        await result;
        expect(await dest.readAsString(), 'original');
      } finally {
        if (handle != -1) close(handle);
        if (!finish.isCompleted) finish.complete();
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
    skip: !Platform.isWindows,
  );

  test(
    'TransferCancelToken invokes every attached listener without overwriting',
    () {
      final token = TransferCancelToken();
      final events = <String>[];
      token.attach(() => events.add('ui_cleanup'));
      token.attach(() => events.add('transport_abort'));
      token.cancel();
      token.cancel(); // idempotent
      token.attach(() => events.add('late_listener'));

      expect(events, ['ui_cleanup', 'transport_abort', 'late_listener']);
    },
  );
}
