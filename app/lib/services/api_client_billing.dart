part of 'api_client.dart';

/// `/api/billing/*` (docs/BILLING.md).
extension BillingApi on ApiClient {
  Future<BillingOverview> billingOverview() async => BillingOverview.fromJson(
    await _teamCall('GET', '/api/billing') as Map<String, dynamic>,
  );

  /// Starts paying for [planId]; returns the page to open in a browser.
  Future<String> startCheckout(String planId, String provider) async {
    final body = await _teamCall('POST', '/api/billing/checkout', {
      'plan_id': planId,
      'provider': provider,
    });
    return (body as Map<String, dynamic>)['url'] as String;
  }

  /// Stripe's page for cancelling or changing the subscription.
  Future<String> billingPortalUrl() async =>
      ((await _teamCall('POST', '/api/billing/portal'))
              as Map<String, dynamic>)['url']
          as String;
}
