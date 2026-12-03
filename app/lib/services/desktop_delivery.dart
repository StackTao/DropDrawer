import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'api_client.dart';

typedef DeliverySession = ({
  ApiClient api,
  String username,
  String device,
  bool cloud,
});

/// Only status and a single file upload are exposed. The server session stays in the app.
class DesktopDelivery {
  DesktopDelivery(this.session, {Map<String, String>? environment})
    : env = environment ?? Platform.environment;

  final DeliverySession? Function() session;
  final Map<String, String> env;
  HttpServer? _server;
  bool get running => _server != null;
  final _active = <TransferCancelToken>{};
  ApiClient? _account;
  String _scope = '';

  String _secret() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(32, (_) => random.nextInt(256)));
  }

  String get _home => env[Platform.isWindows ? 'USERPROFILE' : 'HOME']!;
  Directory get _config => Directory(
    p.join(
      Platform.isWindows
          ? env['LOCALAPPDATA']!
          : env['XDG_CONFIG_HOME'] ?? p.join(_home, '.config'),
      'dropdrawer-cli',
    ),
  );

  // Stage on the destination volume. On Unix createTemp creates a private
  // directory, and the discovery file must stay private after the rename.
  Future<void> _write(File dest, List<int> data, {bool private = false}) async {
    await dest.parent.create(recursive: true);
    final staging = await dest.parent.createTemp('.dropdrawer-');
    try {
      final file = File(p.join(staging.path, 'new'));
      await file.writeAsBytes(data, flush: true);
      if (private && !Platform.isWindows) {
        final mode = await Process.run('/bin/chmod', ['600', file.path]);
        if (mode.exitCode != 0) throw const FileSystemException('chmod');
      }
      await file.rename(dest.path);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  Future<Set<String>> _skillFolders() async {
    final config = env['XDG_CONFIG_HOME'];
    final defaults = {
      'CODEX_HOME': p.join(_home, '.codex'),
      'CLAUDE_CONFIG_DIR': p.join(_home, '.claude'),
      'OPENCODE_CONFIG_DIR': p.join(
        config == null || config.isEmpty ? p.join(_home, '.config') : config,
        'opencode',
      ),
    };
    final roots = {
      p.join(_home, '.agents'),
      for (final key in defaults.keys)
        if (env[key]?.isNotEmpty == true) env[key]!,
    };
    for (final root in [
      ...defaults.values,
      for (final name in ['.cursor', '.gemini', '.copilot'])
        p.join(_home, name),
    ]) {
      if (await Directory(root).exists()) roots.add(root);
    }
    final folders = <String>{};
    for (final root in roots) {
      final dir = Directory(p.join(root, 'skills', 'dropdrawer-push'));
      folders.add(
        await dir.exists()
            ? await dir.resolveSymbolicLinks()
            : dir.absolute.path,
      );
    }
    return folders;
  }

  Future<void> installSkill({File? helper}) async {
    final bin = p.dirname(Platform.resolvedExecutable);
    helper ??= File(
      Platform.isMacOS
          ? p.join(p.dirname(bin), 'Helpers', 'dropdrawer-push')
          : p.join(
              bin,
              Platform.isWindows ? 'dropdrawer-push.exe' : 'dropdrawer-push',
            ),
    );
    if (!await helper.exists()) {
      throw FileSystemException('Missing desktop helper', helper.path);
    }
    final template = await rootBundle.loadString(
      'assets/desktop_push_skill.md',
    );
    final markdown = template.replaceAll(
      '__HELPER_PATH__',
      jsonEncode(helper.absolute.path),
    );
    final folders = await _skillFolders();
    final writes = <({File file, List<int> data, List<int>? old})>[];
    for (final folder in folders) {
      final file = File(p.join(folder, 'SKILL.md'));
      if (await Link(file.path).exists()) {
        throw FileSystemException('Skill conflict', file.path);
      }
      final old = await file.exists() ? await file.readAsBytes() : null;
      if (old != null) {
        final contents = utf8.decode(old);
        if (contents == markdown) continue;
        final normalized = contents.replaceAll('\r\n', '\n');
        const header = '---\nname: dropdrawer-push\ndescription: ';
        if (!normalized.startsWith(
              "${header}Push an explicitly requested local artifact to the user's private DropDrawer",
            ) &&
            !normalized.startsWith(
              '${header}Send a local file the user requests to their private DropDrawer',
            )) {
          throw FileSystemException('Skill conflict', file.path);
        }
      }
      writes.add((file: file, data: utf8.encode(markdown), old: old));
    }
    var applied = 0;
    try {
      for (final change in writes) {
        await _write(change.file, change.data);
        applied++;
      }
    } catch (_) {
      for (final change in writes.take(applied).toList().reversed) {
        if (change.old case final data?) {
          await _write(change.file, data);
        } else {
          await change.file.delete();
        }
      }
      rethrow;
    }
  }

  Future<void> start() async {
    if (running) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final key = _secret(), proof = _secret();
    try {
      await _write(
        File(p.join(_config.path, 'desktop.json')),
        utf8.encode(
          jsonEncode({'port': server.port, 'key': key, 'proof': proof}),
        ),
        private: true,
      );
      _server = server;
      server.listen((request) => _handle(request, key, proof));
    } catch (_) {
      await server.close(force: true);
      rethrow;
    }
  }

  void cancelTransfers() {
    _account = null;
    for (final token in _active.toList()) {
      token.cancel();
    }
  }

  Future<void> stop() async {
    cancelTransfers();
    final server = _server;
    _server = null;
    await server?.close(force: true);
    // Keep the discovery file so an offline desktop never falls back to a
    // separately signed-in CLI account. A new listener replaces both secrets.
  }

  Future<void> _handle(HttpRequest req, String key, String proof) async {
    final res = req.response;
    final token = TransferCancelToken();
    void fail(int status, String code) {
      res.statusCode = status;
      res.write(jsonEncode({'error': code}));
    }

    try {
      res.headers.contentType = ContentType.json;
      if (req.headers.value('authorization') != 'Bearer $key' ||
          req.headers.value('origin') != null ||
          req.uri.hasAuthority) {
        return fail(403, 'forbidden');
      }
      final current = session();
      if (current == null) return fail(401, 'desktop_login');
      if (!identical(current.api, _account)) {
        _scope = _secret();
        _account = current.api;
      }
      if (req.method == 'GET' && req.uri.path == '/status') {
        res.write(
          jsonEncode({
            'proof': proof,
            'scope': _scope,
            'server': current.api.baseUrl,
            'username': current.username,
            'device_id': current.device,
            'cloud_upload_enabled': current.cloud,
          }),
        );
        return;
      }
      if (req.method != 'POST' || req.uri.path != '/push') {
        return fail(404, 'invalid_request');
      }
      if (req.headers.value('x-dropdrawer-scope') != _scope) {
        return fail(409, 'account_changed');
      }
      if (!current.cloud) return fail(403, 'forbidden');
      final name = req.uri.queryParameters['name'] ?? '';
      final hash = req.headers.value('x-content-sha256') ?? '';
      final size = req.contentLength;
      if (name.isEmpty ||
          name.contains('/') ||
          size < 0 ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) {
        return fail(400, 'invalid_file');
      }
      _active.add(token);
      final receipt = await current.api.deliverDesktopFile(
        device: current.device,
        name: name,
        size: size,
        hash: hash,
        bytes: req,
        cancel: token,
      );
      if (!identical(current.api, session()?.api) || token.isCancelled) {
        return fail(409, 'account_changed');
      }
      res.write(jsonEncode(receipt));
    } catch (e) {
      // Cloud provider error bodies may contain signed URLs. Only expose a code.
      final status = e is HttpException
          ? int.tryParse(
              RegExp(r'^HTTP (\d{3})').firstMatch(e.message)?.group(1) ?? '',
            )
          : null;
      fail(
        status ?? 502,
        token.isCancelled
            ? 'account_changed'
            : switch (status) {
                401 => 'desktop_login',
                403 => 'forbidden',
                413 => 'too_large',
                429 => 'rate_limited',
                _ => 'upload_failed',
              },
      );
    } finally {
      _active.remove(token);
      try {
        await res.close();
      } on IOException {
        /* CLI disconnected. */
      }
    }
  }
}
