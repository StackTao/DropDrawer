import 'package:dropdrawer_app/state/clipboard_sync.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late String? clipboard;
  late List<String> sent;
  late ClipboardSync sync;

  setUp(() {
    clipboard = 'already there';
    sent = [];
    sync = ClipboardSync(
      read: () async => clipboard,
      write: (text) async => clipboard = text,
      send: sent.add,
    );
  });

  test(
    'sends new copies, not what was on the clipboard before it started',
    () async {
      await sync.poll();
      expect(sent, isEmpty);
      clipboard = 'copied';
      await sync.poll();
      await sync.poll();
      expect(sent, ['copied']);
    },
  );

  test('received text is written without being sent back', () async {
    await sync.poll();
    await sync.receive('from the mac');
    expect(clipboard, 'from the mac');
    await sync.poll();
    expect(sent, isEmpty);
  });

  test('empty and oversized text is never sent', () async {
    await sync.poll();
    clipboard = '';
    await sync.poll();
    clipboard = 'x' * (ClipboardSync.maxBytes + 1);
    await sync.poll();
    expect(sent, isEmpty);
  });

  test(
    'stopping forgets the last text so a restart does not resend it',
    () async {
      await sync.poll();
      sync.stop();
      clipboard = 'copied while off';
      await sync.poll();
      expect(sent, isEmpty);
    },
  );

  test(
    'a first read with nothing to sync still counts as the starting point',
    () async {
      clipboard = null;
      await sync.poll();
      clipboard = 'first copy';
      await sync.poll();
      expect(sent, ['first copy']);
    },
  );

  test('secret or unchanged reads (null) never send', () async {
    await sync.poll();
    clipboard = null;
    await sync.poll();
    expect(sent, isEmpty);
  });
}
