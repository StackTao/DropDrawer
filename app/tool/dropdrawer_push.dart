// Compiled with the Flutter SDK when building the desktop application.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'delivery_mcp.dart' as mcp;

class DeliveryError implements Exception {
  final String code;
  final bool retryable;
  const DeliveryError(this.code, {this.retryable = false});
}

const offline = DeliveryError('desktop_unavailable');
const deadline = Duration(minutes: 3);

Future<Map<String, dynamic>> response(HttpClientRequest request) async {
  final reply = await request.close().timeout(deadline);
  final bytes = <int>[];
  await for (final chunk in reply.timeout(deadline)) {
    if (bytes.length + chunk.length > 65536) throw offline;
    bytes.addAll(chunk);
  }
  final data = jsonDecode(utf8.decode(bytes));
  if (data is! Map<String, dynamic>) throw offline;
  if (reply.statusCode != 200) {
    final code = data['error'];
    throw DeliveryError(
      code is String ? code : 'upload_failed',
      retryable: [502, 503, 504].contains(reply.statusCode),
    );
  }
  return data;
}

class Desktop {
  final int port;
  final String key, proof;
  Desktop(this.port, this.key, this.proof);

  static Future<Desktop> discover() async {
    final env = Platform.environment;
    final root = Platform.isWindows
        ? env['LOCALAPPDATA']
        : env['XDG_CONFIG_HOME'] ?? p.join(env['HOME']!, '.config');
    if (root == null) throw offline;
    final file = File(p.join(root, 'dropdrawer-cli', 'desktop.json'));
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size > 4096 ||
        (!Platform.isWindows && stat.mode & 0x3f != 0)) {
      throw offline;
    }
    final cfg = jsonDecode(await file.readAsString());
    if (cfg is! Map ||
        cfg['port'] is! int ||
        cfg['port'] < 1 ||
        cfg['port'] > 65535 ||
        cfg['proof'] is! String ||
        cfg['key'] is! String ||
        ![
          cfg['proof'],
          cfg['key'],
        ].every((s) => RegExp(r'^[A-Za-z0-9_-]{43}=$').hasMatch(s))) {
      throw offline;
    }
    return Desktop(cfg['port'], cfg['key'], cfg['proof']);
  }

  Future<Map<String, dynamic>> request({
    Stream<List<int>>? bytes,
    String? name,
    String? scope,
    String? hash,
    int? size,
  }) async {
    final local = Uri.http('127.0.0.1:$port', '/status');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    client.findProxy = (_) => 'DIRECT';
    // Refuse a second connection: only the exact socket that proved the app's
    // identity may receive file bytes, even if its port is recycled.
    var connected = false;
    client.connectionFactory = (_, _, _) {
      if (connected) throw offline;
      connected = true;
      return Socket.startConnect(InternetAddress.loopbackIPv4, port);
    };
    try {
      final status = await client.getUrl(local);
      status.followRedirects = false;
      status.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      final info = await response(status);
      if (info.remove('proof') != proof || info['scope'] is! String) {
        throw offline;
      }
      if (bytes == null) return info;
      if (info['scope'] != scope) throw const DeliveryError('account_changed');
      if (info['cloud_upload_enabled'] != true) {
        throw const DeliveryError('forbidden');
      }
      final upload = await client.postUrl(
        local.replace(path: '/push', queryParameters: {'name': name!}),
      );
      upload.followRedirects = false;
      upload.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      upload.headers.set('x-dropdrawer-scope', scope!);
      upload.headers.set('x-content-sha256', hash!);
      upload.contentLength = size!;
      await upload.addStream(bytes).timeout(deadline);
      final receipt = await response(upload);
      if (receipt['cloud_ready'] != true ||
          receipt['name'] != name ||
          receipt['size'] != size ||
          receipt['sha256'] != hash ||
          receipt['item_id'] is! String) {
        throw const DeliveryError('unverified');
      }
      return receipt;
    } on IOException {
      throw bytes == null
          ? offline
          : const DeliveryError('upload_failed', retryable: true);
    } on TimeoutException {
      throw bytes == null
          ? offline
          : const DeliveryError('upload_failed', retryable: true);
    } finally {
      client.close(force: true);
    }
  }
}

Future<Map<String, dynamic>> push(
  Desktop desktop,
  String path,
  String scope,
) async {
  final source = File(path);
  final before = await source.stat();
  if (before.type != FileSystemEntityType.file) {
    throw const DeliveryError('invalid_file');
  }
  final dir = await Directory.systemTemp.createTemp('dropdrawer-push-');
  RandomAccessFile? handle;
  try {
    final file = File(p.join(dir.path, 'payload'));
    final snapshot = handle = await file.open(mode: FileMode.write);
    // On Unix the snapshot can live solely in the open handle, even if the AI
    // process is interrupted. Windows releases the named file after close.
    if (!Platform.isWindows) await file.delete();
    late String hash;
    final digest = sha256.startChunkedConversion(
      ChunkedConversionSink<Digest>.withCallback(
        (values) => hash = values.single.toString(),
      ),
    );
    await for (final chunk in source.openRead()) {
      digest.add(chunk);
      await snapshot.writeFrom(chunk);
    }
    digest.close();
    final size = await snapshot.length();
    final after = await source.stat();
    if (size != before.size ||
        after.modified != before.modified ||
        after.size != size) {
      throw const DeliveryError('file_changed');
    }
    Stream<List<int>> replay() async* {
      await snapshot.setPosition(0);
      while (true) {
        final chunk = await snapshot.read(256 * 1024);
        if (chunk.isEmpty) break;
        yield chunk;
      }
    }

    for (var attempt = 0; ; attempt++) {
      try {
        return await desktop.request(
          bytes: replay(),
          name: p.basename(path),
          size: size,
          hash: hash,
          scope: scope,
        );
      } on DeliveryError catch (e) {
        if (!e.retryable || attempt != 0) rethrow;
      }
    }
  } finally {
    await handle?.close();
    await dir.delete(recursive: true);
  }
}

String errorCode(Object e) => e is DeliveryError
    ? e.code
    : e is FileSystemException
    ? 'file_error'
    : 'desktop_unavailable';

/// What each failure means, for the AI tool to relay.
const messages = {
  'desktop_unavailable': 'The DropDrawer desktop app is not running, or AI file delivery is off in its preferences.',
  'desktop_login': 'Sign in to the DropDrawer desktop app first.',
  'forbidden': 'Cloud uploads are turned off for this account.',
  'account_changed': 'The desktop app switched accounts during the upload. Try again.',
  'invalid_file': 'That path is not a regular file.',
  'file_changed': 'The file changed while it was being read. Try again once it is finished.',
  'file_error': 'The file could not be read.',
  'too_large': 'The file is larger than this account may upload.',
  'rate_limited': 'Too many uploads right now. Try again later.',
  'unverified': 'The upload could not be verified.',
  'upload_failed': 'The upload failed. Check the network and try again.',
};

/// The helper's own two operations as MCP tools. The desktop is looked up on
/// every call: it may have restarted with new secrets.
Future<Object?> runTool(String name, Map<String, dynamic> args) async {
  final desktop = await Desktop.discover();
  final info = await desktop.request();
  final scope = info.remove('scope') as String;
  if (name == 'desktop_status') return info;
  if (info['cloud_upload_enabled'] != true) throw const DeliveryError('forbidden');
  var path = (args['path'] as String).trim();
  final home = Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
  if (home != null && (path == '~' || path.startsWith('~/'))) path = home + path.substring(1);
  return push(desktop, p.absolute(path), scope);
}

Map<String, Object?> reportError(Object e) {
  final code = errorCode(e);
  return {
    'code': code,
    'message': messages[code] ?? code,
    'retryable': e is DeliveryError && e.retryable,
  };
}

Future<void> main(List<String> args) async {
  stdout.encoding = utf8;
  stderr.encoding = utf8;
  if (args.length == 1 && args.single == 'mcp') return mcp.serve(runTool, reportError);
  try {
    final status =
        args.length == 2 && args[0] == 'status' && args[1] == '--json';
    final send =
        args.length == 4 &&
        args[0] == 'push' &&
        args[1] == '--json' &&
        args[2] == '--';
    if (!status && !send) throw const DeliveryError('usage');
    final desktop = await Desktop.discover();
    final info = await desktop.request();
    final scope = info.remove('scope') as String;
    if (send && info['cloud_upload_enabled'] != true) {
      throw const DeliveryError('forbidden');
    }
    stdout.writeln(
      jsonEncode(status ? info : await push(desktop, args.last, scope)),
    );
  } catch (e) {
    final code = errorCode(e);
    stderr.writeln(
      jsonEncode({
        'error': {'code': code},
      }),
    );
    exitCode = code == 'desktop_login' ? 4 : 1;
  }
}
