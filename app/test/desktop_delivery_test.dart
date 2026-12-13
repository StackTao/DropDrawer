import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/desktop_delivery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'detects agent directories and checks all conflicts before writing',
    () async {
      final home = await Directory.systemTemp.createTemp('drawer tools ');
      addTearDown(() => home.delete(recursive: true));
      final bridge = DesktopDelivery(
        () => null,
        environment: {
          'HOME': home.path,
          'USERPROFILE': home.path,
          'CLAUDE_CONFIG_DIR': '${home.path}/custom',
        },
      );
      final helper = File(Platform.resolvedExecutable);
      File skill(String root) =>
          File('${home.path}/$root/skills/dropdrawer-push/SKILL.md');
      const roots = [
        '.codex',
        '.cursor',
        '.gemini',
        '.copilot',
        '.config/opencode',
      ];
      for (final root in roots) {
        await Directory('${home.path}/$root').create(recursive: true);
      }
      final conflict = skill('.cursor');
      await conflict.parent.create(recursive: true);
      await conflict.writeAsString(
        '---\nname: dropdrawer-push\ndescription: Mine\n---',
      );
      await expectLater(
        bridge.installSkill(helper: helper),
        throwsA(isA<FileSystemException>()),
      );
      expect(await skill('.agents').exists(), isFalse);
      await conflict.delete();
      await bridge.installSkill(helper: helper);
      await bridge.installSkill(helper: helper);
      for (final root in [...roots, 'custom']) {
        expect(
          await skill(root).readAsString(),
          await skill('.agents').readAsString(),
        );
      }
      expect(await skill('.claude').exists(), isFalse);
    },
  );

  test('adds the MCP server to installed AI tools without touching anything else', () async {
    final home = await Directory.systemTemp.createTemp('drawer mcp ');
    addTearDown(() => home.delete(recursive: true));
    final env = {
      'HOME': home.path,
      'USERPROFILE': home.path,
      'APPDATA': '${home.path}/AppData',
      'XDG_CONFIG_HOME': '${home.path}/xdg',
    };
    final bridge = DesktopDelivery(() => null, environment: env);
    final helper = File(Platform.resolvedExecutable);
    final entry = DesktopDelivery.mcpEntry(helper);
    final claudeDir = Platform.isMacOS
        ? '${home.path}/Library/Application Support/Claude'
        : Platform.isWindows
        ? '${home.path}/AppData/Claude'
        : '${home.path}/xdg/Claude';
    final claude = File('$claudeDir/claude_desktop_config.json');
    final cursor = File('${home.path}/.cursor/mcp.json');

    // Neither tool installed: nothing is written.
    expect(await bridge.installMcp(helper: helper), isEmpty);
    expect(await Directory('${home.path}/.cursor').exists(), isFalse);

    await claude.parent.create(recursive: true);
    await cursor.parent.create(recursive: true);
    final others = {
      'theme': 'dark',
      'mcpServers': {
        'files': {'command': 'npx', 'args': ['files']},
      },
    };
    await cursor.writeAsString(jsonEncode(others));
    if (!Platform.isWindows) await Process.run('/bin/chmod', ['640', cursor.path]);
    expect(await bridge.installMcp(helper: helper), ['Claude Desktop', 'Cursor']);
    final merged = jsonDecode(await cursor.readAsString());
    expect(merged['theme'], 'dark');
    expect(merged['mcpServers']['files'], {'command': 'npx', 'args': ['files']});
    expect(merged['mcpServers']['dropdrawer'], entry);
    expect(jsonDecode(await claude.readAsString())['mcpServers']['dropdrawer'], entry);
    if (!Platform.isWindows) {
      expect((await cursor.stat()).mode & 0x1ff, 0x1a0, reason: 'preserve 0640');
    }

    // Again: nothing changes. A dropdrawer server the user set up stays theirs,
    // and a file that isn't JSON is left alone.
    final before = await claude.lastModified();
    expect(await bridge.installMcp(helper: helper), ['Claude Desktop', 'Cursor']);
    expect(await claude.lastModified(), before);
    final own = {
      'mcpServers': {
        'dropdrawer': {'command': '/usr/local/bin/dropdrawer-push', 'args': ['mcp'], 'env': {'CUSTOM': '1'}},
      },
    };
    await claude.writeAsString(jsonEncode(own));
    await cursor.writeAsString('{ "mcpServers": { // a comment\n } }');
    expect(await bridge.installMcp(helper: helper), isEmpty);
    expect(jsonDecode(await claude.readAsString()), own);
    expect(await cursor.readAsString(), contains('// a comment'));
    expect(
      jsonDecode(DesktopDelivery.mcpConfigText(helper))['mcpServers']['dropdrawer'],
      entry,
    );
  });

  test(
    'installed skill uses the running desktop account and fails closed after logout or shutdown',
    () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      final home = await Directory.systemTemp.createTemp('drawer-delivery-');
      addTearDown(() => home.delete(recursive: true));
      final env = {
        ...Platform.environment,
        for (final key in [
          'HOME',
          'CODEX_HOME',
          'CLAUDE_CONFIG_DIR',
          'OPENCODE_CONFIG_DIR',
          'USERPROFILE',
          'XDG_CONFIG_HOME',
          'LOCALAPPDATA',
        ])
          key: home.path,
      };
      final cloud = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => cloud.close(force: true));
      final url = 'http://127.0.0.1:${cloud.port}';
      const name = '文 件.txt', id = 'c4a05342-e56e-418c-8454-596f97b4b7fe';
      final payload = utf8.encode('artifact');
      final hash = sha256.convert(payload).toString();
      final source = File('${home.path}/$name');
      await source.writeAsBytes(payload);
      final item = {
        'id': id,
        'user_id': 'a',
        'owner_device_id': 'desktop',
        'size': payload.length,
        'name': name,
        'cloud_ready': false,
      };
      var puts = 0;
      cloud.listen((req) async {
        expect(req.headers.value('authorization'), 'Bearer test-session');
        switch (req.uri.path) {
          case '/api/drawer/items':
            expect(req.headers.value('idempotency-key'), hasLength(64));
            final data = jsonDecode(await utf8.decoder.bind(req).join());
            expect(data['device_id'], 'desktop');
            expect(data['name'], name);
            req.response.write(jsonEncode(item));
          case '/api/drawer/items/$id/upload':
            expect(
              await req.fold<List<int>>([], (a, b) => a..addAll(b)),
              payload,
            );
            puts++;
            item['cloud_ready'] = true;
            req.response.write(jsonEncode(item));
          case '/api/drawer/items/$id/download-plan':
            req.response.write(
              jsonEncode({
                'item_id': id,
                'cloud': {'url': '/download', 'content_sha256': hash},
              }),
            );
          default:
            req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final api = ApiClient(baseUrl: url, token: 'test-session');
      DeliverySession? account = (
        api: api,
        username: 'first',
        device: 'desktop',
        cloud: true,
      );
      final bridge = DesktopDelivery(() => account, environment: env);
      addTearDown(bridge.stop);
      final packaged = Platform.environment['DROPDRAWER_TEST_DELIVERY_HELPER'];
      // Signed Mac builds resolve the AOT runtime and snapshot beside this launcher.
      final helper = File(
        packaged ?? '${home.path}/dropdrawer-push${Platform.isWindows ? '.exe' : ''}',
      );
      if (packaged == null) {
        final config = jsonDecode(
          await File('.dart_tool/package_config.json').readAsString(),
        );
        final flutter = Directory.fromUri(
          Uri.parse(config['flutterRoot'] as String),
        );
        final dart = File(
          '${flutter.path}/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? '.exe' : ''}',
        );
        final build = await Process.run(dart.path, [
          'compile',
          'exe',
          '--packages=.dart_tool/package_config.json',
          'tool/dropdrawer_push.dart',
          '-o',
          helper.path,
        ]);
        expect(build.exitCode, 0, reason: '${build.stdout} ${build.stderr}');
      }
      final skill = File(
        '${home.path}/.agents/skills/dropdrawer-push/SKILL.md',
      );
      await skill.parent.create(recursive: true);
      await skill.writeAsString(
        "---\nname: dropdrawer-push\ndescription: Push an explicitly requested local artifact to the user's private DropDrawer\n---\nUse python3",
      );
      await bridge.installSkill(helper: helper);
      final instructions = await skill.readAsString();
      expect(instructions, contains(jsonEncode(helper.absolute.path)));
      expect(instructions, isNot(contains('python')));
      await bridge.start();
      Future<ProcessResult> cli(List<String> args) => Process.run(
        helper.path,
        args,
        environment: {...env, 'PATH': home.path},
        includeParentEnvironment: false,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      final push = ['push', '--json', '--', source.path];
      final result = await cli(push);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(jsonDecode(result.stdout)['sha256'], hash);
      expect(jsonDecode((await cli(push)).stdout)['already_available'], true);
      expect(puts, 1);

      // The same helper as an MCP server: AI tools call it over stdio.
      final server = await Process.start(
        helper.path,
        ['mcp'],
        environment: {...env, 'PATH': home.path},
        includeParentEnvironment: false,
      );
      final calls = [
        {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}},
        {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
        {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
        {'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {'name': 'push_file', 'arguments': {'path': source.path}}},
        {'jsonrpc': '2.0', 'id': 4, 'method': 'tools/call', 'params': {'name': 'desktop_status', 'arguments': {}}},
        {'jsonrpc': '2.0', 'id': 5, 'method': 'tools/call', 'params': {'name': 'push_file', 'arguments': {'path': source.path, 'x': 1}}},
        {'jsonrpc': '2.0', 'id': 6, 'method': 'tools/call', 'params': {'name': 'push_file', 'arguments': {'path': '${home.path}/missing'}}},
        {'jsonrpc': '2.0', 'id': 7, 'method': 'tools/call', 'params': {'name': 'send_text', 'arguments': {}}},
      ];
      server.stdin.write('${calls.map(jsonEncode).join('\n')}\nnot json\n');
      await server.stdin.close();
      final replies = await server.stdout.transform(utf8.decoder).transform(const LineSplitter())
          .map((line) => jsonDecode(line) as Map<String, dynamic>).toList();
      expect(await server.exitCode, 0);
      expect(replies.map((r) => r['id']), [1, 2, 3, 4, 5, 6, 7, null], reason: 'no reply to a notification');
      expect(replies[0]['result']['protocolVersion'], '2025-06-18');
      expect((replies[1]['result']['tools'] as List).map((t) => t['name']), ['push_file', 'desktop_status']);
      Map<String, dynamic> body(Map<String, dynamic> reply) =>
          jsonDecode(reply['result']['content'][0]['text'] as String) as Map<String, dynamic>;
      expect(replies[2]['result']['isError'], false);
      expect(body(replies[2])['sha256'], hash);
      expect(puts, 1, reason: 'the same file is not uploaded twice');
      expect(body(replies[3])['username'], 'first');
      expect(body(replies[3]).containsKey('scope'), isFalse);
      expect(body(replies[4])['error']['code'], 'invalid_arguments');
      expect(body(replies[5])['error']['code'], isNot('invalid_arguments'));
      expect(replies[5]['result']['isError'], true);
      expect(replies[6]['error']['code'], -32602);
      expect(replies[7]['error']['code'], -32700);
      expect(
        (await cli(['push', '--json', '--', '${home.path}/missing'])).exitCode,
        isNot(0),
      );
      final cfg = jsonDecode(
        await File('${home.path}/dropdrawer-cli/desktop.json').readAsString(),
      );
      final local = 'http://127.0.0.1:${cfg['port']}';
      expect((await http.get(Uri.parse('$local/status'))).statusCode, 403);
      final headers = {'Authorization': 'Bearer ${cfg['key']}'};
      final status = jsonDecode(
        (await http.get(Uri.parse('$local/status'), headers: headers)).body,
      );
      account = (
        api: ApiClient(baseUrl: url, token: 'second'),
        username: 'second',
        device: 'other',
        cloud: true,
      );
      final stale = await http.post(
        Uri.parse('$local/push'),
        headers: {...headers, 'x-dropdrawer-scope': status['scope']},
      );
      expect(stale.statusCode, 409);
      expect(
        jsonDecode((await cli(['status', '--json'])).stdout)['username'],
        'second',
      );
      account = null;
      final loggedOut = await cli(push);
      expect(loggedOut.exitCode, 4);
      expect(jsonDecode(loggedOut.stderr)['error']['code'], 'desktop_login');
      await bridge.stop();
      final closed = await cli(push);
      expect(jsonDecode(closed.stderr)['error']['code'], 'desktop_unavailable');
    },
  );
}
