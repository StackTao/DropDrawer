import 'dart:convert';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/models/teams.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/share_view.dart';
import 'package:dropdrawer_app/ui/theme.dart';
import 'package:dropdrawer_app/ui/item_preview_view.dart';
import 'package:dropdrawer_app/ui/teams_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  bool phone = false;
  @override
  bool get isLinux => false;
  @override
  bool get isAndroid => phone;
  @override
  Future<void> setModalOpen(bool open) async {}
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  _Window get windowService => _window;
}

const _server = 'https://drawer.example.test';
const _team = {'id': 't', 'name': 'Studio', 'role': 'owner', 'member_count': 2};
const _invite = 'abcdefghijklmnopqrstuvwxyz123456';
const _link = {
  'code': 'link',
  'item_id': 'a',
  'item_name': 'Draft',
  'share_path': '/s/link',
  'item_count': 2,
  'has_passcode': true,
  'max_downloads': 5,
  'download_count': 1,
};

DrawerItem _item(String id) => DrawerItem.fromJson({
  'id': id,
  'name': '$id.pdf',
  'user_id': 'u',
  'owner_device_id': 'desktop',
  'cloud_ready': true,
  'created_at': '2026-01-01T00:00:00Z',
});

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder.last);
  await tester.tap(finder.last);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Controller c;
  late List<http.Request> calls;
  late MockClient client;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    c = _Controller()
      ..serverUrl = _server
      ..debugApi = ApiClient(baseUrl: _server, token: 'test')
      ..user = UserProfile.fromJson({'id': 'u', 'username': 'owner'});
    calls = [];
    client = MockClient((r) async {
      calls.add(r);
      final path = r.url.path;
      expect(r.headers['authorization'], 'Bearer test');
      final data = switch ((r.method, path)) {
        ('GET', '/api/teams') => [_team],
        ('POST', '/api/teams' || '/api/teams/join') => _team,
        ('POST', '/api/teams/t/invites') => {'code': _invite},
        ('GET', '/api/teams/t/members') => [
          {'user_id': 'u', 'username': 'owner', 'role': 'owner'},
          {'user_id': 'v', 'username': 'visitor', 'role': 'member'},
        ],
        ('GET', '/api/teams/t/audit') => [
          {'action': 'member.join', 'actor_username': 'visitor'},
        ],
        ('GET', '/api/teams/t/branding') => {
          'allowed': true,
          'display_name': 'Studio',
        },
        ('PUT', '/api/teams/t/branding') => {
          'allowed': true,
          ...jsonDecode(r.body) as Map<String, dynamic>,
        },
        (_, '/api/teams/t/branding/logo') => {
          'allowed': true,
          'logo_url': r.method == 'PUT' ? '/logo' : null,
        },
        ('GET', '/api/shares') => [_link],
        ('POST', '/api/shares' || '/api/drawer/items/a/share') => _link,
        ('DELETE', _) || ('PATCH', _) => null,
        _ => throw StateError('Unexpected request: ${r.method} $path'),
      };
      return http.Response(
        jsonEncode(data),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
  });
  tearDown(() => c.dispose());
  test(
    'team lifecycle refreshes membership and scopes invitations to this server',
    () async {
      await http.runWithClient(() async {
        expect((await c.createTeam(' Studio '))?.isOwner, true);
        expect(jsonDecode(calls.first.body), {'name': 'Studio'});
        await c.renameTeam('t', ' New ');
        expect(jsonDecode(calls[calls.length - 2].body), {'name': 'New'});
        final invite = await c.createTeamInviteLink(
          't',
          role: TeamRole.admin,
          maxUses: 2,
        );
        expect(jsonDecode(calls.last.body), {'role': 'admin', 'max_uses': 2});
        final before = calls.length;
        expect(
          await c.joinTeam(
            invite!.replaceFirst('drawer.example', 'other.example'),
          ),
          isNull,
        );
        expect(calls.length, before);
        expect((await c.joinTeam(invite))?.id, 't');
        await c.setTeamMemberRole('t', 'v', TeamRole.admin);
        expect(jsonDecode(calls[calls.length - 2].body), {'role': 'admin'});
        expect((await c.uploadTeamLogo('t', [1, 2]))?.logoUrl, '/logo');
        expect((await c.deleteTeamLogo('t'))?.logoUrl, isNull);
        await c.leaveTeam('t');
        expect(calls[calls.length - 2].url.path, '/api/teams/t/members/u');
        await c.deleteTeam('t');
        expect(calls[calls.length - 2].method, 'DELETE');
      }, () => client);
    },
  );

  testWidgets('owner manages members and validates branding before saving', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(650, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: c,
              builder: (_, _) => TeamsView(controller: c, onBack: () {}),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.text('Studio'));
      expect(find.text('visitor'), findsWidgets);
      await _tap(tester, find.byTooltip(l10n.more));
      await _tap(tester, find.text(l10n.makeAdmin));
      expect(
        calls.any(
          (r) => r.method == 'PATCH' && r.url.path.endsWith('/members/v'),
        ),
        true,
      );
      await _tap(tester, find.text(l10n.renameTeam));
      await tester.enterText(find.byType(TextField), 'Design');
      await _tap(tester, find.text(l10n.done));
      expect(calls.any((r) => r.body.contains('Design')), true);
      await _tap(tester, find.text(l10n.brandTitle));
      final fields = find.byType(TextField);
      expect(fields, findsNWidgets(4));
      await tester.enterText(fields.at(1), 'blue');
      await _tap(tester, find.text(l10n.brandSave));
      expect(c.statusBanner, l10n.brandColorInvalid);
      expect(calls.last.method, 'GET');
      await tester.enterText(fields.at(1), '#112233');
      await tester.enterText(fields.at(3), ' studio.example.test ');
      await _tap(tester, find.text(l10n.brandSave));
      expect(c.statusBanner, l10n.brandSaved);
      expect(jsonDecode(calls.last.body), {
        'display_name': 'Studio',
        'accent_color': '#112233',
        'background_color': null,
        'custom_domain': 'studio.example.test',
      });
    }, () => client);
  });

  test(
    'share requires a selection, refreshes after creation and revokes locally',
    () async {
      await http.runWithClient(() async {
        await expectLater(c.createShareLinkForItems([]), throwsStateError);
        expect(calls, isEmpty);
        await c.createShareLinkForItem(
          _item('a'),
          passcode: ' 1234 ',
          maxDownloads: 1,
        );
        expect(jsonDecode(calls.first.body)['passcode'], '1234');
        expect(c.shareLinks.single.code, 'link');
        await c.revokeShareLink('link');
        expect(calls.last.method, 'DELETE');
        expect(c.shareLinks, isEmpty);
      }, () => client);
    },
  );

  for (final phone in [true, false]) {
    testWidgets(
      'preview shows transfers and keeps sealed text uncopyable (phone=$phone)',
      (tester) async {
        c.windowService.phone = phone;
        await tester.binding.setSurfaceSize(Size(phone ? 400 : 620, 1100));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        Future<void> preview(Map<String, dynamic> extra) async {
          final item = DrawerItem.fromJson({
            'id': 'a',
            'name': 'report.pdf',
            'owner_device_name': 'Desktop',
            'user_id': 'u',
            'owner_device_id': 'remote',
            'created_at': '2026-01-01T00:00:00Z',
            'cloud_ready': true,
            'storage_backend_name': 'Drive',
            'transfer_mode': 'cloud_cached',
            ...extra,
          });
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: UiDensity(
                  touch: phone,
                  child: ItemPreviewView(
                    controller: c,
                    item: item,
                    onBack: () {},
                    onShare: () {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        c.activeTransfers['a'] = TransferProgress(
          itemId: 'a',
          transferred: 60,
          total: 120,
          speedBps: 12,
          channel: 'p2p_relay',
          finished: false,
        );
        c.outgoingTransfers['tx'] = TransferProgress(
          itemId: 'a',
          transferred: 15,
          total: 120,
          speedBps: 12,
          channel: 'p2p_direct',
          sendingTo: 'receiver',
          finished: false,
        );
        await preview({});
        expect(find.textContaining('50%'), findsWidgets);
        expect(find.byType(LinearProgressIndicator), findsWidgets);
        c.activeTransfers.clear();
        c.outgoingTransfers.clear();
        await preview({'name': 'image.jpg', 'mime_type': 'image/jpeg'});
        expect(find.byType(InteractiveViewer), findsNothing);
        await preview({'kind': 'text', 'text_content': 'note'});
        await _tap(tester, find.text(l10n.copyAllText));
        expect(c.statusBanner, l10n.copiedAllText);
        await preview({
          'kind': 'text',
          'name': 'encrypted',
          'text_content': 'sealed',
          'encryption': {'plain_size': 4},
        });
        expect(find.text(l10n.e2eeLockedItem), findsOneWidget);
        expect(find.text(l10n.copyAllText), findsNothing);
        expect(find.byTooltip(l10n.createShareLink), findsNothing);
      },
    );

    testWidgets('protected bundle copies the URL and passcode (phone=$phone)', (
      tester,
    ) async {
      c.windowService.phone = phone;
      await tester.binding.setSurfaceSize(Size(phone ? 400 : 620, 1250));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = call.arguments['text'] as String;
          }
          return null;
        },
      );
      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: UiDensity(
                touch: phone,
                child: ShareView(
                  controller: c,
                  targetItems: [_item('a'), _item('b')],
                  onBack: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await _tap(tester, find.byTooltip(l10n.generateA4CharacterPasscode));
        await _tap(tester, find.text(l10n.createBundleLinkAndCopy));
        final request = calls.singleWhere((r) => r.method == 'POST');
        final body = jsonDecode(request.body);
        expect(body['item_ids'], ['a', 'b']);
        expect(body['passcode'], hasLength(4));
        expect(copied, contains(body['passcode']));
        expect(copied, contains('/s/link'));
        expect(c.shareLinks.single.downloadCount, 1);
      }, () => client);
    });
  }
}
