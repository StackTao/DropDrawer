import 'dart:convert';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/teams.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/space_bar.dart';
import 'package:dropdrawer_app/ui/team_detail_view.dart';
import 'package:dropdrawer_app/ui/teams_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;
}

Map<String, dynamic> _item(String id, {String? team, String? addedBy}) => {
  'id': id,
  'user_id': 'u',
  'owner_device_id': 'mac',
  'kind': 'file',
  'name': '$id.pdf',
  'created_at': '2026-01-01T00:00:00Z',
  'team_id': ?team,
  'added_by': ?addedBy,
};

String _event(String type, Object? payload) =>
    jsonEncode({'type': type, 'payload': payload});

const _design = TeamInfo(
  id: 't1',
  name: 'Design',
  role: TeamRole.admin,
  memberCount: 3,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('invite links', () {
    const server = 'https://drop.example.com';
    const code = 'abcdefghijklmnopqrstuvwxyzAB_-12';

    test('round-trip and only work on the server they were made for', () {
      final link = const TeamInviteLink(server: server, code: code).toLink();
      expect(link, startsWith('dropdrawer://team?'));
      final parsed = TeamInviteLink.parse(link, currentServer: server)!;
      expect((parsed.server, parsed.code), (server, code));
      expect(parsed.matches('https://DROP.example.com/'), isTrue);
      expect(parsed.matches('https://evil.example.com'), isFalse);
      expect(parsed.matches('http://drop.example.com'), isFalse);
    });

    test('a bare code belongs to the current server; junk is refused', () {
      final bare = TeamInviteLink.parse('  $code\n', currentServer: server)!;
      expect(bare.server, server);
      expect(TeamInviteLink.parse('short', currentServer: server), isNull);
      expect(
        TeamInviteLink.parse(
          'dropdrawer://pair?server=$server&code=$code',
          currentServer: server,
        ),
        isNull,
      );
      expect(
        TeamInviteLink.parse(
          'dropdrawer://team?server=$server&code=has%20space',
          currentServer: server,
        ),
        isNull,
      );
    });
  });

  test('roles order and unknown roles read as member', () {
    expect(TeamRole.parse('owner').atLeast(TeamRole.admin), isTrue);
    expect(TeamRole.parse('member').atLeast(TeamRole.admin), isFalse);
    expect(TeamRole.parse('emperor'), TeamRole.member);
  });

  test('live events only touch the drawer on screen', () {
    final c = _Controller();
    addTearDown(c.dispose);
    c.debugHandleWsMessage(
      _event('snapshot', {
        'devices': [],
        'items': [_item('mine')],
      }),
    );
    c.debugHandleWsMessage(_event('item_added', _item('team-1', team: 't1')));
    expect(c.items.map((i) => i.id), ['mine']);

    c.teams = [_design];
    c.teamId = 't1';
    c.items = [];
    c.debugHandleWsMessage(_event('item_added', _item('personal')));
    c.debugHandleWsMessage(
      _event('item_added', _item('team-2', team: 't1', addedBy: 'bob')),
    );
    c.debugHandleWsMessage(
      _event('item_added', _item('other-team', team: 't9')),
    );
    // A reconnect snapshot carries only the personal drawer.
    c.debugHandleWsMessage(
      _event('snapshot', {
        'devices': [],
        'items': [_item('mine')],
      }),
    );
    expect(c.items.map((i) => i.id), ['team-2']);
    expect(c.items.single.addedBy, 'bob');
    c.debugHandleWsMessage(_event('item_deleted', {'item_id': 'team-2'}));
    expect(c.items, isEmpty);
  });

  test('a reconnect snapshot catches up the open team drawer', () async {
    final c = _Controller()
      ..debugApi = ApiClient(baseUrl: 'https://drop.example.com', token: 't')
      ..teamId = 't1';
    addTearDown(c.dispose);
    c.debugHandleWsMessage(_event('item_added', _item('removed', team: 't1')));
    final client = MockClient((req) async {
      expect(req.url.path, '/api/drawer/items');
      expect(req.url.queryParameters['space'], 'team:t1');
      return http.Response(jsonEncode([_item('new', team: 't1')]), 200);
    });
    await http.runWithClient(() async {
      c.debugHandleWsMessage(_event('snapshot', {
        'devices': [],
        'items': [_item('personal')],
      }));
      await Future<void>.delayed(Duration.zero);
    }, () => client);
    expect(c.items.map((i) => i.id), ['new']);

    // Switching drawers before the HTTP response must discard that team list.
    await http.runWithClient(() async {
      c.debugHandleWsMessage(_event('snapshot', {'devices': [], 'items': []}));
      c.teamId = null;
      c.debugHandleWsMessage(_event('snapshot', {
        'devices': [],
        'items': [_item('personal')],
      }));
      await Future<void>.delayed(Duration.zero);
    }, () => client);
    expect(c.items.map((i) => i.id), ['personal']);
  });

  testWidgets('the drawer switcher appears only for accounts in a team', (
    tester,
  ) async {
    final c = _Controller();
    addTearDown(c.dispose);
    Widget app() => MaterialApp(
      home: Scaffold(
        body: SpaceBar(controller: c, mobile: false, onManage: () {}),
      ),
    );
    await tester.pumpWidget(app());
    expect(find.text(l10n.personalDrawer), findsNothing);

    c.teams = [_design];
    await tester.pumpWidget(app());
    expect(find.text(l10n.personalDrawer), findsOneWidget);
    c.teamId = 't1';
    await tester.pumpWidget(app());
    expect(find.text(l10n.teamDrawerLabel('Design')), findsOneWidget);
  });

  testWidgets('team pages fit the narrow drawer', (tester) async {
    final c = _Controller();
    addTearDown(c.dispose);
    c.teams = [
      _design,
      const TeamInfo(
        id: 't2',
        name: 'A team with a really rather long name',
        role: TeamRole.owner,
        memberCount: 12,
      ),
    ];
    Widget narrow(Widget child) => MaterialApp(
      home: Scaffold(
        body: Center(child: SizedBox(width: 300, height: 600, child: child)),
      ),
    );
    await tester.pumpWidget(narrow(TeamsView(controller: c, onBack: () {})));
    await tester.pump();
    expect(find.text('Design'), findsOneWidget);
    expect(find.text(l10n.createTeam), findsWidgets);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(
      narrow(
        TeamDetailView(
          controller: c,
          team: c.teams[1],
          onBack: () {},
          onOpenDrawer: () {},
        ),
      ),
    );
    await tester.pump();
    expect(find.text(l10n.openTeamDrawer), findsOneWidget);
    expect(find.text(l10n.inviteAdmin), findsOneWidget);
    expect(find.text(l10n.deleteTeam), findsOneWidget);
    expect(find.text(l10n.leaveTeam), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('storage calls act on the team drawer on screen', () async {
    final urls = <String>[];
    final client = MockClient((req) async {
      urls.add(req.url.toString());
      return http.Response('[]', 200);
    });
    final api = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
    await http.runWithClient(() async {
      await api.listStorageBackends();
      api.storageTeamId = 't1';
      await api.listStorageBackends();
      await api.deleteStorageBackend('b/1');
    }, () => client);
    expect(urls, [
      'https://drop.example.com/api/storage',
      'https://drop.example.com/api/storage?space=team%3At1',
      'https://drop.example.com/api/storage/b%2F1?space=team%3At1',
    ]);
  });

  test('branding parses, colors are checked, and logos upload as raw bytes', () async {
    final b = TeamBranding.fromJson({
      'display_name': 'Studio',
      'accent_color': '#ff3300',
      'logo_url': '/api/branding/t1/logo?v=1',
      'allowed': true,
    });
    expect(b.displayName, 'Studio');
    expect(b.allowed, isTrue);
    expect(b.customDomain, isNull);
    expect(isBrandColor('#FF3300'), isTrue);
    expect(isBrandColor(''), isTrue);
    expect(isBrandColor('red'), isFalse);
    expect(isBrandColor('#ff33001'), isFalse);

    late http.Request seen;
    final client = MockClient((req) async {
      seen = req;
      return http.Response(jsonEncode({'allowed': true, 'logo_url': '/x'}), 200);
    });
    final api = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
    final saved = await http.runWithClient(() => api.uploadTeamLogo('t/1', [0x89, 0x50]), () => client);
    expect(saved.logoUrl, '/x');
    expect(seen.method, 'PUT');
    expect(seen.url.toString(), 'https://drop.example.com/api/teams/t%2F1/branding/logo');
    expect(seen.bodyBytes, [0x89, 0x50]);
    expect(seen.headers['Content-Type'], isNull);
  });
}
