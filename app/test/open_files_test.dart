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
      service.onSharedPayload = (files, texts) => received = files;
      if (!service.hasDesktopChannel) return;
      const codec = StandardMethodCodec();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            'com.dropdrawer/drawer_window',
            codec.encodeMethodCall(
              const MethodCall('onOpenFiles', ['/tmp/a.txt', '']),
            ),
            (_) {},
          );
      expect(received, ['/tmp/a.txt']);
    },
  );
}
