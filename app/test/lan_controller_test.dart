import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/lan.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/nearby_view.dart';
import 'package:flutter/material.dart';
import 'package:dropdrawer_app/state/lan_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Backend implements LanBackend {
  final configured = <Map<String, dynamic>>[];
  final sent = <Map<String, dynamic>>[];
  final responses = <(String, String?)>[];
  final events = <Map<String, dynamic>>[];
  LanPoll next = const LanPoll();
  bool visible = false;

  @override
  Future<bool> ensureNode() async => true;
  @override
  bool configure(Map<String, dynamic> request) {
    configured.add(request);
    visible = (request['visibility'] as Map)['mode'] != 'off';
    return visible;
  }

  @override
  LanPoll poll() {
    final poll = LanPoll(
      visible: visible,
      peers: next.peers,
      offers: next.offers,
      sends: next.sends,
    );
    next = LanPoll(peers: next.peers, offers: next.offers);
    return poll;
  }

  @override
  String send(Map<String, dynamic> request) {
    sent.add(request);
    return 'send-${sent.length}';
  }

  @override
  void respond(String offerId, String? inbox) =>
      responses.add((offerId, inbox));
  @override
  List<Map<String, dynamic>> takeTransferEvents() {
    final out = List.of(events);
    events.clear();
    return out;
  }
}

const _peer = LanPeer(
  nodeId: 'node-b',
  name: 'Phone',
  addrs: ['192.168.1.2:4000'],
);
const _offer = LanOffer(
  offerId: 'o1',
  fromNodeId: 'node-a',
  senderName: 'Mac',
  files: [LanFileOffer(itemId: 'lan-1', name: 'a.pdf', size: 10)],
);

LanController _controller(_Backend backend, List<String> messages) =>
    LanController(
      backend: backend,
      deviceName: () async => 'My Mac',
      inbox: () async => '/downloads',
      onMessage: messages.add,
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('visibility is applied, remembered, and a timed one expires', () async {
    final backend = _Backend();
    final lan = _controller(backend, []);
    addTearDown(lan.dispose);
    await lan.open();
    expect(backend.configured.last['discovery'], isTrue);
    expect(backend.configured.last['name'], 'My Mac');
    await lan.setVisibility(LanVisibility.tenMinutes);
    expect(backend.configured.last['visibility'], {
      'mode': 'everyone_for',
      'minutes': 10,
    });
    expect(
      (await SharedPreferences.getInstance()).getString('lan_visibility'),
      'tenMinutes',
    );

    backend.visible = false; // the ten minutes ran out in the core
    lan.refresh();
    expect(lan.visibility, LanVisibility.off);
  });

  test('offers are accepted into the inbox or declined', () async {
    final backend = _Backend()
      ..next = const LanPoll(visible: true, offers: [_offer]);
    final messages = <String>[];
    final lan = _controller(backend, messages);
    addTearDown(lan.dispose);
    await lan.open();
    lan.refresh();
    expect(lan.offers.single.offerId, 'o1');
    expect(messages, hasLength(1), reason: 'a new offer is announced once');
    lan.refresh();
    expect(messages, hasLength(1));

    await lan.accept(_offer);
    expect(backend.responses.single, ('o1', '/downloads'));
    expect(lan.offers, isEmpty);
    await lan.decline(_offer);
    expect(backend.responses.last, ('o1', null));
  });

  test('sends report how the other side answered', () async {
    final backend = _Backend()..next = const LanPoll(peers: [_peer]);
    final messages = <String>[];
    final lan = _controller(backend, messages);
    addTearDown(lan.dispose);
    await lan.open();
    lan.refresh();
    expect(lan.peers.single.name, 'Phone');

    await lan.send(_peer, ['/tmp/a.pdf']);
    expect(backend.sent.single['peer'], _peer.toJson());
    expect(backend.sent.single['sender_name'], 'My Mac');
    expect(lan.waitingFor, ['Phone']);
    backend.next = const LanPoll(
      sends: [LanSendResult(sendId: 'send-1', outcome: 'declined')],
    );
    lan.refresh();
    expect(lan.waitingFor, isEmpty);
    expect(messages.last, contains('Phone'));
  });

  test(
    'finished incoming files are listed with where they were saved',
    () async {
      final backend = _Backend()
        ..next = const LanPoll(visible: true, offers: [_offer]);
      final lan = _controller(backend, []);
      addTearDown(lan.dispose);
      await lan.open();
      lan.refresh();
      await lan.accept(_offer);
      expect(LanController.ownsEvent({'item_id': 'lan-1'}), isTrue);
      expect(LanController.ownsEvent({'item_id': 'item-1'}), isFalse);
      lan.handleTransferEvent({
        'item_id': 'lan-1',
        'bytes_transferred': 5,
        'total_bytes': 10,
        'finished': false,
      });
      expect(lan.progress['lan-1'], 0.5);
      lan.handleTransferEvent({
        'item_id': 'lan-1',
        'bytes_transferred': 10,
        'total_bytes': 10,
        'finished': true,
        'saved_path': '/downloads/a.pdf',
      });
      expect(lan.received.single.path, '/downloads/a.pdf');
      expect(lan.progress, isEmpty);
    },
  );

  testWidgets('the nearby page lists offers and devices', (tester) async {
    final backend = _Backend()
      ..next = const LanPoll(visible: true, offers: [_offer], peers: [_peer]);
    final lan = _controller(backend, []);
    final c = _Drawer(lan);
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: NearbyPage(controller: c)));
    await tester.pump();
    lan.refresh();
    await tester.pump();
    expect(find.text('Mac'), findsOneWidget);
    expect(find.text('Phone'), findsOneWidget);
    await tester.tap(find.text(l10n.accept));
    await tester.pump();
    expect(backend.responses.single, ('o1', '/downloads'));
    await tester.pumpWidget(const SizedBox());
  });
}

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
}

class _Drawer extends DropDrawerController {
  _Drawer(this._lan);
  final LanController _lan;
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;
  @override
  LanController get lan => _lan;
}
