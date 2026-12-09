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
      final helper = File(
        '${home.path}/dropdrawer-push${Platform.isWindows ? '.exe' : ''}',
      );
      final packaged = Platform.environment['DROPDRAWER_TEST_DELIVERY_HELPER'];
      if (packaged != null) {
        await File(packaged).copy(helper.path);
      } else {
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
