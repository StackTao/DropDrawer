import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/billing.dart';
import '../models/models.dart';
import '../state/drawer_controller.dart';
import 'phone_page.dart';
import 'teams_view.dart';
import 'theme.dart';

/// The account's plan, what it uses, and the plans it can buy (docs/BILLING.md).
/// Payment opens in the browser; on iOS the app only shows the plan.
class BillingView extends StatefulWidget {
  const BillingView({
    super.key,
    required this.controller,
    required this.onBack,
    @visibleForTesting this.initialOverview,
  });

  /// Shown before the first load finishes (tests).
  final BillingOverview? initialOverview;

  final DropDrawerController controller;
  final VoidCallback onBack;

  @override
  State<BillingView> createState() => _BillingViewState();
}

class _BillingViewState extends State<BillingView> {
  BillingOverview? _overview;
  ClientBilling? _seenBilling;

  DropDrawerController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_onControllerChanged);
    _seenBilling = c.billing;
    _overview = widget.initialOverview;
    unawaited(_load());
  }

  @override
  void dispose() {
    c.removeListener(_onControllerChanged);
    super.dispose();
  }

  /// A payment finishing sends `config_changed`: reload when the plan moves.
  void _onControllerChanged() {
    final billing = c.billing;
    if (billing?.planId != _seenBilling?.planId ||
        billing?.until != _seenBilling?.until) {
      _seenBilling = billing;
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final overview = await c.loadBilling();
    if (mounted && overview != null) setState(() => _overview = overview);
  }

  @override
  Widget build(BuildContext context) {
    final o = _overview;
    return AdaptivePage(
      title: l10n.billingTitle,
      desktopHeader: TeamPageHeader(
        controller: c,
        title: l10n.billingTitle,
        onBack: widget.onBack,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
        children: o == null
            ? [
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CupertinoActivityIndicator()),
                ),
              ]
            : [
                _currentPlan(o),
                const SizedBox(height: 12),
                _usage(o),
                if (c.canBuyPlans && o.upgrades.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _plans(o),
                ],
                if (c.windowService.isIOS) ...[
                  const SizedBox(height: 10),
                  Text(
                    l10n.billingManageOnWeb,
                    style: TextStyle(
                      fontSize: 11,
                      color: MacPalette.textTertiary,
                    ),
                  ),
                ],
              ],
      ),
    );
  }

  Widget _currentPlan(BillingOverview o) {
    final until = o.until;
    final subtitle = until == null
        ? null
        : o.canceled
        ? l10n.billingEndsOn(AppLocale.shortDate(until))
        : l10n.billingValidUntil(AppLocale.shortDate(until));
    return TeamGroup(
      header: l10n.billingCurrentPlan,
      children: [
        TeamRow(
          title: o.planName ?? l10n.billingNoPlan,
          subtitle: subtitle,
          leading: Icon(
            CupertinoIcons.star_circle,
            size: 16,
            color: MacPalette.accent,
          ),
        ),
        if (o.canManage && !c.windowService.isIOS)
          TeamRow(
            title: l10n.billingManage,
            action: true,
            onTap: () => unawaited(c.openBillingPortal()),
          ),
      ],
    );
  }

  Widget _usage(BillingOverview o) {
    final u = o.usage;
    final l = o.limits;
    String of(int used, int? max) =>
        max == null ? '$used' : l10n.billingUsedOf('$used', '$max');
    String bytesOf(int used, int? max) => max == null
        ? formatBytes(used)
        : l10n.billingUsedOf(formatBytes(used), formatBytes(max));
    return TeamGroup(
      header: l10n.billingUsage,
      children: [
        TeamRow(
          title: l10n.billingCloudStorage,
          trailing: _value(bytesOf(u.cloudBytes, l.localQuotaBytes)),
        ),
        TeamRow(
          title: l10n.billingItems,
          trailing: _value(of(u.items, l.maxItems)),
        ),
        TeamRow(
          title: l10n.billingDevices,
          trailing: _value(of(u.devices, l.maxDevices)),
        ),
        TeamRow(
          title: l10n.billingOwnedTeams,
          trailing: _value(of(u.ownedTeams, l.maxTeams)),
        ),
        TeamRow(
          title: l10n.billingRelayTraffic,
          trailing: _value(formatBytes(u.relayBytesThisMonth)),
        ),
      ],
    );
  }

  Widget _value(String text) => Text(
    text,
    style: TextStyle(fontSize: 12, color: MacPalette.textSecondary),
  );

  Widget _plans(BillingOverview o) {
    return TeamGroup(
      header: l10n.billingUpgrade,
      children: [
        for (final plan in o.upgrades)
          TeamRow(
            title: plan.name,
            subtitle: l10n.billingPrice(
              _price(plan.priceCents, o.currency),
              '${plan.periodDays}',
            ),
            trailing: Icon(
              CupertinoIcons.chevron_right,
              size: 13,
              color: MacPalette.textTertiary,
            ),
            onTap: () => unawaited(_buy(plan)),
          ),
      ],
    );
  }

  static String _price(int cents, String currency) {
    final amount = (cents / 100).toStringAsFixed(2);
    return currency == 'CNY' ? '¥$amount' : '$amount $currency';
  }

  Future<void> _buy(BillingPlan plan) async {
    final provider = plan.providers.length == 1
        ? plan.providers.single
        : await _pickProvider(plan);
    if (provider == null) return;
    await c.buyPlan(plan, provider);
  }

  Future<String?> _pickProvider(BillingPlan plan) =>
      showModalBottomSheet<String>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  l10n.billingPayWith,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              for (final p in plan.providers)
                ListTile(
                  title: Text(providerLabel(p)),
                  onTap: () => Navigator.of(ctx).pop(p),
                ),
            ],
          ),
        ),
      );
}

String providerLabel(String provider) => switch (provider) {
  'stripe' => l10n.billingProviderCard,
  'alipay' => l10n.billingProviderAlipay,
  'wechat' => l10n.billingProviderWechat,
  _ => provider,
};
