import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/services/launch_args.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('files after --add are taken from the launch arguments', () {
    expect(filesFromLaunchArgs(['--add', r'C:\a.txt', r'C:\b c.pdf']), [
      r'C:\a.txt',
      r'C:\b c.pdf',
    ]);
    expect(filesFromLaunchArgs(['--background']), isEmpty);
    expect(
      filesFromLaunchArgs([
        '--background',
        '--add',
        '/tmp/a',
        '--add',
        '/tmp/b',
        '',
      ]),
      ['/tmp/a', '/tmp/b'],
    );
    expect(filesFromLaunchArgs(['/tmp/not-flagged']), isEmpty);
    // The Linux menu entry is `dropdrawer --add %F`: no files from the menu.
    expect(filesFromLaunchArgs(['--add']), isEmpty);
  });

  test(
    'files the system hands to a running app arrive as a shared payload',
    () async {
      final service = DrawerWindowService();
      List<String>? received;
      List<String>? receivedTexts;
      service.onSharedPayload = (files, texts) {
        received = files;
        receivedTexts = texts;
      };
      if (!service.hasDesktopChannel) return;
      const codec = StandardMethodCodec();
      Future<void> send(MethodCall call) => TestDefaultBinaryMessengerBinding
          .instance.defaultBinaryMessenger
          .handlePlatformMessage(
            'com.dropdrawer/drawer_window',
            codec.encodeMethodCall(call),
            (_) {},
          );
      await send(const MethodCall('onOpenFiles', ['/tmp/a.txt', '']));
      expect(received, ['/tmp/a.txt']);
      expect(receivedTexts, isEmpty);

      // The macOS Shortcuts action sends text the same way.
      await send(const MethodCall('onOpenText', 'meeting notes'));
      expect(received, isEmpty);
      expect(receivedTexts, ['meeting notes']);
      received = null;
      await send(const MethodCall('onOpenText', '  '));
      expect(received, isNull, reason: 'blank text is not added');
    },
  );
}
