import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('desktop notification round-trips the item ID', (tester) async {
    const channel = MethodChannel('com.dropdrawer/drawer_window');
    final messenger = tester.binding.defaultBinaryMessenger;
    MethodCall? sent;
    messenger.setMockMethodCallHandler(channel, (call) async {
      sent = call;
      return null;
    });
    final service = DrawerWindowService();
    String? clicked;
    service.onNotificationClicked = (id) => clicked = id;
    await service.showNotification('Transfer complete', 'file', itemId: 'abc');
    expect(sent?.method, 'showNotification');
    expect(sent?.arguments['itemId'], 'abc');
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('onNotificationClicked', 'abc')),
      (_) {},
    );
    expect(clicked, 'abc');
    channel.setMethodCallHandler(null);
  });
}
