import 'dart:convert';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/billing.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/billing_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Window extends DrawerWindowService {
  _Window({this.ios = false});
  final bool ios;
  @override
  bool get isLinux => false;
  @override
  bool get isIOS => ios;
}

class _Controller extends DropDrawerController {
  _Controller({bool ios = false}) : _window = _Window(ios: ios);
  final _Window _window;
  @override
  DrawerWindowService get windowService => _window;
}

final _overviewJson = {
  'enabled': true,
  'currency': 'CNY',
  'plans': [
    {
      'id': 'free',
      'name': 'Free',
      'is_default': true,
      'limits': {'max_items': 50},
      'providers': [],
    },
    {
      'id': 'pro',
      'name': 'Pro',
      'price_cents': 1200,
      'period_days': 30,
      'limits': {'local_quota_bytes': 107374182400},
      'features': {'teams': true},
      'providers': ['alipay', 'wechat'],
    },
  ],
  'current': {
    'plan_id': 'free',
    'plan_name': 'Free',
    'max_items': 50,
    'teams': false,
  },
  'usage': {
    'devices': 2,
    'items': 12,
    'cloud_bytes': 1048576,
    'owned_teams': 0,
    'relay_bytes_this_month': 0,
  },
  'can_manage': false,
};

void main() {
  test(
    'overview and client config parse, and only buyable plans are offered',
    () {
      final o = BillingOverview.fromJson(_overviewJson);
      expect(o.planId, 'free');
      expect(o.limits.maxItems, 50);
      expect(o.usage.items, 12);
      expect(o.upgrades.map((p) => p.id), ['pro']);
      expect(o.upgrades.single.teams, isTrue);

      final cfg = ClientConfig.fromJson({
        'server_version': '1',
        'billing': {
          'plan_id': 'pro',
          'plan_name': 'Pro',
          'until': '2027-01-01T00:00:00Z',
          'can_upgrade': true,
        },
      });
      expect(cfg.billing!.planName, 'Pro');
      expect(cfg.billing!.until!.toUtc().year, 2027);
      expect(ClientConfig.fromJson({'server_version': '1'}).billing, isNull);
    },
  );

  test(
    'checkout posts the plan and provider and returns the payment page',
    () async {
      late http.Request seen;
      final client = MockClient((req) async {
        seen = req;
        return http.Response(
          jsonEncode({'order_id': 'o', 'url': 'https://pay.example.com/o'}),
          200,
        );
      });
      final api = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
      final url = await http.runWithClient(
        () => api.startCheckout('pro', 'alipay'),
        () => client,
      );
      expect(url, 'https://pay.example.com/o');
      expect(seen.url.path, '/api/billing/checkout');
      expect(jsonDecode(seen.body), {'plan_id': 'pro', 'provider': 'alipay'});
    },
  );

  testWidgets(
    'the plan page shows usage and upgrades, but no purchase on iOS',
    (tester) async {
      Future<void> show(_Controller c) async {
        c.clientConfig = ClientConfig.fromJson({
          'server_version': '1',
          'billing': {
            'plan_id': 'free',
            'plan_name': 'Free',
            'can_upgrade': true,
          },
        });
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 300,
                  height: 700,
                  child: BillingView(
                    controller: c,
                    onBack: () {},
                    initialOverview: BillingOverview.fromJson(_overviewJson),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      final desktop = _Controller();
      addTearDown(desktop.dispose);
      await show(desktop);
      expect(find.text('Free'), findsOneWidget);
      expect(find.text(l10n.billingUsedOf('12', '50')), findsOneWidget);
      expect(find.text('Pro'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final phone = _Controller(ios: true);
      addTearDown(phone.dispose);
      await show(phone);
      expect(find.text('Pro'), findsNothing);
      expect(find.text(l10n.billingManageOnWeb), findsOneWidget);
    },
  );
}
