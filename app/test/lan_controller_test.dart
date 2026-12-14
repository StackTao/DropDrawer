import 'dart:async';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/lan.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/ui/drawer_screen.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/nearby_view.dart';
import 'package:flutter/material.dart';
import 'package:dropdrawer_app/state/lan_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:super_clipboard/super_clipboard.dart'
    show AsyncValueChanged, DataReader, ReadProgress;
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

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

  test(
    'reopening Nearby does not renew timed visibility or restart discovery',
    () async {
      final backend = _Backend();
      final lan = _controller(backend, []);
      addTearDown(lan.dispose);
      await lan.open();
      await lan.setVisibility(LanVisibility.tenMinutes);
      final count = backend.configured.length;
      await lan.close();
      await lan.open();
      expect(backend.configured, hasLength(count));
    },
  );

  test(
    'closing while discovery starts cannot enable it after closing',
    () async {
      final backend = _Backend();
      final name = Completer<String>();
      final lan = LanController(
        backend: backend,
        deviceName: () => name.future,
        inbox: () async => '/downloads',
        onMessage: (_) {},
      );
      addTearDown(lan.dispose);
      final opening = lan.open();
      final closing = lan.close();
      name.complete('Desktop');
      await Future.wait([opening, closing]);
      expect(backend.configured.where((c) => c['discovery'] == true), isEmpty);
    },
  );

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

  test('pending offers are deduplicated by node, not display name', () async {
    const other = LanPeer(nodeId: 'node-c', name: 'Phone');
    final backend = _Backend()..next = const LanPoll(peers: [_peer, other]);
    final lan = _controller(backend, []);
    addTearDown(lan.dispose);
    await lan.open();
    expect(lan.displayName(_peer), isNot(lan.displayName(other)));
    await Future.wait([
      lan.send(_peer, ['a.pdf']),
      lan.send(_peer, ['a.pdf']),
      lan.send(other, ['b.pdf']),
    ]);
    expect(backend.sent.map((s) => s['peer']['node_id']), ['node-b', 'node-c']);
  });

  testWidgets('closing Nearby stops discovery but still consumes the reply', (
    tester,
  ) async {
    final backend = _Backend()..next = const LanPoll(peers: [_peer]);
    final lan = _controller(backend, []);
    addTearDown(lan.dispose);
    await lan.open();
    await lan.send(_peer, ['a.pdf']);
    await lan.close();
    expect(backend.configured.last['discovery'], isFalse);
    backend.next = const LanPoll(
      sends: [LanSendResult(sendId: 'send-1', outcome: 'declined')],
    );
    await tester.pump(const Duration(seconds: 1));
    expect(lan.waitingForPeer(_peer), isFalse);
    expect(lan.sendStatus, l10n.lanDeclined('Phone'));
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

  for (final windows in [true, false]) {
    testWidgets(
      '${windows ? "Windows" : "macOS"} Nearby keeps the edge handle, corners and file drop',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 600);
        addTearDown(tester.view.reset);
        final backend = _Backend()..next = const LanPoll(peers: [_peer]);
        final c = _Drawer(_controller(backend, []))
          ..user = UserProfile(id: 'u1', username: 'alice')
          ..token = 'test';
        addTearDown(c.dispose);
        final window = c._window
          ..windows = windows
          ..edgeMode = true
          ..drawerMode = 'expanded';
        await tester.pumpWidget(MaterialApp(home: DrawerScreen(controller: c)));
        await tester.tap(find.byTooltip(l10n.nearby));
        await tester.pumpAndSettle();
        expect(
          find.ancestor(
            of: find.byType(NearbyPage),
            matching: find.byType(DropRegion),
          ),
          findsOneWidget,
        );
        expect(
          find.ancestor(
            of: find.byType(NearbyPage),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is ClipRRect &&
                  w.borderRadius == BorderRadius.circular(windows ? 8 : 16),
            ),
          ),
          findsOneWidget,
        );
        await tester.tap(find.text(l10n.nearbySendFiles));
        await tester.pump();
        expect(backend.sent.single['paths'], ['/tmp/send.pdf']);
        expect(window.modalOpen, isFalse);

        final target = find.descendant(
          of: find.byType(NearbyPage),
          matching: find.byType(DropRegion),
        );
        final session = _FileSession();
        final pos = DropPosition(local: Offset.zero, global: Offset.zero);
        final over = DropOverEvent(session: session, position: pos);
        expect(
          await tester.widget<DropRegion>(target).onDropOver(over),
          DropOperation.forbidden,
        );
        backend.next = const LanPoll(
          peers: [_peer],
          sends: [LanSendResult(sendId: 'send-1', outcome: 'declined')],
        );
        c.lan.refresh();
        await tester.pump();
        expect(find.text(l10n.lanDeclined('Phone')), findsOneWidget);
        final peerRegion = tester.widget<DropRegion>(target);
        expect(await peerRegion.onDropOver(over), DropOperation.copy);
        await tester.pump();
        expect(find.text(l10n.nearbyDropTo('Phone')), findsOneWidget);
        peerRegion.onDropLeave!(DropEvent(session: session));
        await tester.pump();
        expect(find.text(l10n.nearbyDropTo('Phone')), findsNothing);
        expect(await peerRegion.onDropOver(over), DropOperation.copy);
        session.items.add(_FileItem());
        await peerRegion.onPerformDrop(
          PerformDropEvent(
            session: session,
            position: pos,
            acceptedOperation: DropOperation.copy,
          ),
        );
        await tester.pump();
        expect(
          backend.sent.last['paths'],
          List.filled(2, _FileItem.file.toFilePath()),
        );
        expect(backend.sent.last['peer'], _peer.toJson());
        expect(c.dropped, isEmpty);
        expect(find.byType(NearbyPage), findsOneWidget);

        window.drawerMode = 'collapsed';
        tester.view.physicalSize = const Size(12, 80);
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(6, 40));
        await tester.pump();
        expect(window.drawerMode, 'expanded');
        tester.view.physicalSize = const Size(360, 600);
        await tester.pumpAndSettle();
        expect(find.byType(NearbyPage), findsOneWidget);
        if (windows) {
          window.drawerMode = 'drag_pill';
          tester.view.physicalSize = const Size(252, 48);
          await tester.pumpAndSettle();
          expect(find.text(l10n.dragHereToDropIntoThe), findsOneWidget);
        }
        final region = tester.widget<DropRegion>(find.byType(DropRegion).first);
        await region.onPerformDrop(
          PerformDropEvent(
            session: _FileSession(),
            position: DropPosition(local: Offset.zero, global: Offset.zero),
            acceptedOperation: DropOperation.copy,
          ),
        );
        tester.view.physicalSize = const Size(360, 600);
        await tester.pumpAndSettle();
        expect(find.byType(NearbyPage), findsNothing);
        expect(c.dropped, [_FileItem.file.toFilePath()]);
        expect(backend.sent, hasLength(2));
        backend.next = const LanPoll(
          sends: [LanSendResult(sendId: 'send-2', outcome: 'accepted')],
        );
        await tester.pump(const Duration(seconds: 1));
        expect(c.lan.sendStatus, l10n.lanAccepted('Phone'));
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('the nearby page lists offers and devices', (tester) async {
    final backend = _Backend()
      ..next = const LanPoll(visible: true, offers: [_offer], peers: [_peer]);
    final lan = _controller(backend, []);
    final c = _Drawer(lan);
    addTearDown(c.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NearbyPage(controller: c, onBack: () {}),
        ),
      ),
    );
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
  bool windows = false;
  @override
  bool get isWindows => windows;
  @override
  bool get supportsEdgeDrawer => true;
  @override
  Future<void> setMainDrawerActive(bool active) async {}
  @override
  Future<void> setModalOpen(bool open) async => modalOpen = open;
  @override
  Future<void> expandDrawer() async => drawerMode = 'expanded';
  @override
  Future<List<String>> pickFilesNative() async => ['/tmp/send.pdf'];
  @override
  bool get isLinux => false;
}

class _Drawer extends DropDrawerController {
  final dropped = <String>[];
  @override
  Future<void> addFilesToDrawer(List<String> paths) async =>
      dropped.addAll(paths);
  _Drawer(this._lan);
  final LanController _lan;
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;
  @override
  LanController get lan => _lan;
}

class _FileSession extends DropSession {
  @override
  final items = <DropItem>[_FileItem()];
  @override
  Set<DropOperation> get allowedOperations => {DropOperation.copy};
  @override
  Listenable get onDisposed => ChangeNotifier();
}

class _FileItem extends DropItem implements DataReader {
  static final file = Uri.file('/tmp/drop.pdf');
  @override
  DataReader get dataReader => this;
  @override
  bool canProvide(DataFormat format) => format == Formats.fileUri;
  @override
  ReadProgress? getValue<T extends Object>(
    ValueFormat<T> format,
    AsyncValueChanged<T?> onValue, {
    ValueChanged<Object>? onError,
  }) {
    onValue(file as T);
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
