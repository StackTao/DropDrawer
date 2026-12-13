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

  /// The helper bundled next to the app (`app/tool/dropdrawer_push.dart`).
  static File bundledHelper() {
    final bin = p.dirname(Platform.resolvedExecutable);
    return File(
      Platform.isMacOS
          ? p.join(p.dirname(bin), 'Helpers', 'dropdrawer-push')
          : p.join(
              bin,
              Platform.isWindows ? 'dropdrawer-push.exe' : 'dropdrawer-push',
            ),
    );
  }

  Future<File> _existingHelper(File? helper) async {
    helper ??= bundledHelper();
    if (!await helper.exists()) {
      throw FileSystemException('Missing desktop helper', helper.path);
    }
    return helper;
  }

  /// Writes every change, or none: a failure puts back what was written.
  Future<void> _applyAll(
    List<({File file, List<int> data, List<int>? old, bool private})> writes,
  ) async {
    var applied = 0;
    try {
      for (final change in writes) {
        await _write(change.file, change.data, private: change.private);
        applied++;
      }
    } catch (_) {
      for (final change in writes.take(applied).toList().reversed) {
        if (change.old case final data?) {
          await _write(change.file, data, private: change.private);
        } else {
          await change.file.delete();
        }
      }
      rethrow;
    }
  }

  Future<void> installSkill({File? helper}) async {
    helper = await _existingHelper(helper);
    final template = await rootBundle.loadString(
      'assets/desktop_push_skill.md',
    );
    final markdown = template.replaceAll(
      '__HELPER_PATH__',
      jsonEncode(helper.absolute.path),
    );
    final folders = await _skillFolders();
    final writes =
        <({File file, List<int> data, List<int>? old, bool private})>[];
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
      writes.add(
        (file: file, data: utf8.encode(markdown), old: old, private: false),
      );
    }
    await _applyAll(writes);
  }

  static const mcpName = 'dropdrawer';

  /// The `mcpServers` entry that starts the helper's MCP mode.
  static Map<String, Object> mcpEntry(File helper) => {
    'command': helper.absolute.path,
    'args': ['mcp'],
  };

  /// For AI tools this app doesn't configure: paste into their settings.
  static String mcpConfigText(File helper) =>
      const JsonEncoder.withIndent('  ').convert({
        'mcpServers': {mcpName: mcpEntry(helper)},
      });

  /// AI tools whose MCP settings are a JSON file of their own, by name.
  /// Claude Code and Codex keep theirs in files they manage themselves, and
  /// already get the skill.
  Map<String, File> _mcpConfigs() {
    final xdg = env['XDG_CONFIG_HOME'];
    final claude = Platform.isMacOS
        ? p.join(_home, 'Library', 'Application Support', 'Claude')
        : Platform.isWindows
        ? (env['APPDATA'] == null ? null : p.join(env['APPDATA']!, 'Claude'))
        : p.join(
            xdg == null || xdg.isEmpty ? p.join(_home, '.config') : xdg,
            'Claude',
          );
    return {
      if (claude != null)
        'Claude Desktop': File(p.join(claude, 'claude_desktop_config.json')),
      'Cursor': File(p.join(_home, '.cursor', 'mcp.json')),
    };
  }

  static bool _isHelperEntry(Object? entry) {
    final command = entry is Map ? entry['command'] : null;
    return command is String &&
        p.basenameWithoutExtension(command) == 'dropdrawer-push';
  }

  /// Adds the helper's MCP server to installed AI tools (their folder
  /// exists) and returns their names. Leaves alone a file that isn't JSON,
  /// a link, and a `dropdrawer` server the user set up themselves (such as
  /// the CLI, which uses this app's delivery too). Other servers and
  /// settings are kept as they are.
  Future<List<String>> installMcp({File? helper}) async {
    final entry = mcpEntry(await _existingHelper(helper));
    final names = <String>[];
    final writes =
        <({File file, List<int> data, List<int>? old, bool private})>[];
    for (final MapEntry(key: name, value: file) in _mcpConfigs().entries) {
      if (!await file.parent.exists() || await Link(file.path).exists()) {
        continue;
      }
      var config = <String, dynamic>{};
      List<int>? old;
      var private = false;
      if (await file.exists()) {
        old = await file.readAsBytes();
        private = !Platform.isWindows && (await file.stat()).mode & 0x3f == 0;
        try {
          final parsed = old.isEmpty ? <String, dynamic>{} : jsonDecode(utf8.decode(old));
          if (parsed is! Map<String, dynamic>) continue;
          config = parsed;
        } on FormatException {
          continue;
        }
      }
      final servers = config['mcpServers'] ?? <String, dynamic>{};
      if (servers is! Map<String, dynamic>) continue;
      final current = servers[mcpName];
      final same = jsonEncode(current) == jsonEncode(entry);
      if (current != null && !same && !_isHelperEntry(current)) continue;
      names.add(name);
      if (same) continue;
      final updated = {
        ...config,
        'mcpServers': {...servers, mcpName: entry},
      };
      writes.add((
        file: file,
        data: utf8.encode(
          '${const JsonEncoder.withIndent('  ').convert(updated)}\n',
        ),
        old: old,
        private: private,
      ));
    }
    await _applyAll(writes);
    return names;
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
