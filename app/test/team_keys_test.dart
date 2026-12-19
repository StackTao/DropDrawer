import 'package:dropdrawer_app/models/e2ee.dart';
import 'package:dropdrawer_app/models/teams.dart';
import 'package:dropdrawer_app/services/e2ee_key_store.dart';
import 'package:dropdrawer_app/services/p2p_ffi.dart';
import 'package:dropdrawer_app/state/e2ee_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final bridge = P2pFfiBridge();
  final available = bridge.loadLibrary() && bridge.supportsE2ee;

  test(
    'team grants and rotation preserve content for approved devices',
    () {
      E2eeSession session(String id) {
        final s = E2eeSession(bridge, MemoryE2eeKeyStore());
        s.keys = s.newDeviceKeys().withAccountKey(s.newAccount(id).accountKey);
        return s;
      }

      final owner = session('owner'), member = session('member');
      final clients = {'a': owner, 'b': member};
      final grants = <String, dynamic>{};
      TeamKeyState state(
        int epoch, {
        bool pending = false,
        List<dynamic> items = const [],
        String? proof,
      }) => TeamKeyState({
        'epoch': epoch,
        'pending': pending,
        'proof': proof,
        'items': items,
        'devices': [
          for (final e in clients.entries)
            {
              'device_id': e.key,
              'name': e.key,
              'username': e.key,
              'public_key': e.value.keys!.publicKey,
              'sealed': grants[e.key]?['sealed'],
              'approved': grants.containsKey(e.key),
            },
        ],
      });
      grants.addAll(owner.teamChange('t', 'a', state(0))['devices']);
      owner.acceptTeamKey('t', 'a', state(1));
      member.acceptTeamKey('t', 'b', state(1));
      expect(() => member.newContent(3, team: 't'), throwsStateError);
      final old = state(1);
      grants.addAll(
        owner.teamChange('t', 'a', old, approve: old.devices.last)['devices'],
      );
      member.acceptTeamKey('t', 'b', state(1));
      final file = member.newContent(5, name: '共享.pdf', team: 't');
      expect(owner.contentKeyFor(file.record, team: 't'), file.contentKey);
      expect(
        owner.pullToken('f', 'ak1:team:t:x'),
        member.pullToken('f', 'ak1:team:t:x'),
      );
      final change = owner.teamChange(
        't',
        'a',
        state(
          1,
          pending: true,
          items: [
            {'id': 'f', ...file.record.toJson()},
          ],
        ),
      );
      grants
        ..clear()
        ..addAll(change['devices']);
      expect(
        () => member.acceptTeamKey('t', 'b', state(2, proof: 'bad')),
        throwsStateError,
      );
      member.acceptTeamKey('t', 'b', state(2, proof: change['proof']));
      expect(
        () => member.contentKeyFor(file.record, team: 't'),
        throwsStateError,
      );
      final next = ItemEncryption.fromJson({
        ...file.record.toJson(),
        'key_epoch': 2,
        'wrapped_key': change['items']['f'],
      });
      expect(member.contentKeyFor(next, team: 't'), file.contentKey);
      member.reset();
      expect(member.teamKeys, isEmpty);
    },
    skip: available ? false : 'native library not built',
  );
}
