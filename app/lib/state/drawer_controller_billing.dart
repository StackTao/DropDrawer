part of 'drawer_controller.dart';

/// Plans on servers that sell them (docs/BILLING.md). Payment happens in the
/// browser; the server applies it and sends `config_changed`.
extension DrawerBilling on DropDrawerController {
  ClientBilling? get billing => clientConfig?.billing;

  /// Buying in the app isn't offered on iOS: App Store rules.
  bool get canBuyPlans =>
      !windowService.isIOS && (billing?.canUpgrade ?? false);

  Future<BillingOverview?> loadBilling() =>
      _teamAction((api) => api.billingOverview());

  /// Opens the payment page for [plan] through [provider].
  Future<bool> buyPlan(BillingPlan plan, String provider) async {
    final url = await _teamAction(
      (api) => api.startCheckout(plan.id, provider),
    );
    if (url == null) return false;
    await windowService.openExternalUrl(url);
    statusBanner = l10n.billingFinishInBrowser;
    _changed();
    return true;
  }

  Future<void> openBillingPortal() async {
    final url = await _teamAction((api) => api.billingPortalUrl());
    if (url != null) await windowService.openExternalUrl(url);
  }
}
