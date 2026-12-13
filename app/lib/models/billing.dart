/// Plans and usage on servers that sell them (docs/BILLING.md).
library;

int? _int(Object? v) => v is num ? v.toInt() : null;

/// Plan summary carried by `/api/client/config`.
class ClientBilling {
  final String? planId;
  final String? planName;
  final DateTime? until;
  final bool canUpgrade;

  const ClientBilling({
    this.planId,
    this.planName,
    this.until,
    this.canUpgrade = false,
  });

  factory ClientBilling.fromJson(Map<String, dynamic> json) => ClientBilling(
    planId: json['plan_id'] as String?,
    planName: json['plan_name'] as String?,
    until: DateTime.tryParse(json['until'] as String? ?? '')?.toLocal(),
    canUpgrade: json['can_upgrade'] == true,
  );
}

/// Limits of a plan, or those in force for the account. Null: no limit.
class PlanLimits {
  final int? localQuotaBytes;
  final int? maxDevices;
  final int? maxItems;
  final int? maxShareExpiresHours;
  final int? maxTeams;

  const PlanLimits({
    this.localQuotaBytes,
    this.maxDevices,
    this.maxItems,
    this.maxShareExpiresHours,
    this.maxTeams,
  });

  factory PlanLimits.fromJson(Map<String, dynamic> json) => PlanLimits(
    localQuotaBytes: _int(json['local_quota_bytes']),
    maxDevices: _int(json['max_devices']),
    maxItems: _int(json['max_items']),
    maxShareExpiresHours: _int(json['max_share_expires_hours']),
    maxTeams: _int(json['max_teams']),
  );
}

class BillingPlan {
  final String id;
  final String name;
  final int priceCents;
  final int periodDays;
  final bool isDefault;
  final PlanLimits limits;
  final bool teams;
  final bool brandPage;

  /// `stripe`, `alipay`, `wechat`: the ways this plan can be bought.
  final List<String> providers;

  const BillingPlan({
    required this.id,
    required this.name,
    this.priceCents = 0,
    this.periodDays = 30,
    this.isDefault = false,
    this.limits = const PlanLimits(),
    this.teams = false,
    this.brandPage = false,
    this.providers = const [],
  });

  factory BillingPlan.fromJson(Map<String, dynamic> json) {
    final features = json['features'] as Map<String, dynamic>? ?? const {};
    return BillingPlan(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      priceCents: _int(json['price_cents']) ?? 0,
      periodDays: _int(json['period_days']) ?? 30,
      isDefault: json['is_default'] == true,
      limits: PlanLimits.fromJson(
        json['limits'] as Map<String, dynamic>? ?? const {},
      ),
      teams: features['teams'] == true,
      brandPage: features['brand_page'] == true,
      providers: [
        for (final p in json['providers'] as List<dynamic>? ?? const [])
          if (p is String) p,
      ],
    );
  }
}

class BillingUsage {
  final int devices;
  final int items;
  final int cloudBytes;
  final int ownedTeams;
  final int relayBytesThisMonth;

  const BillingUsage({
    this.devices = 0,
    this.items = 0,
    this.cloudBytes = 0,
    this.ownedTeams = 0,
    this.relayBytesThisMonth = 0,
  });

  factory BillingUsage.fromJson(Map<String, dynamic> json) => BillingUsage(
    devices: _int(json['devices']) ?? 0,
    items: _int(json['items']) ?? 0,
    cloudBytes: _int(json['cloud_bytes']) ?? 0,
    ownedTeams: _int(json['owned_teams']) ?? 0,
    relayBytesThisMonth: _int(json['relay_bytes_this_month']) ?? 0,
  );
}

/// `GET /api/billing`.
class BillingOverview {
  final bool enabled;
  final String currency;
  final List<BillingPlan> plans;
  final String? planId;
  final String? planName;
  final DateTime? until;
  final bool canceled;
  final PlanLimits limits;
  final BillingUsage usage;
  final bool canManage;

  const BillingOverview({
    this.enabled = false,
    this.currency = 'CNY',
    this.plans = const [],
    this.planId,
    this.planName,
    this.until,
    this.canceled = false,
    this.limits = const PlanLimits(),
    this.usage = const BillingUsage(),
    this.canManage = false,
  });

  factory BillingOverview.fromJson(Map<String, dynamic> json) {
    final current = json['current'] as Map<String, dynamic>? ?? const {};
    return BillingOverview(
      enabled: json['enabled'] == true,
      currency: json['currency'] as String? ?? 'CNY',
      plans: [
        for (final p in json['plans'] as List<dynamic>? ?? const [])
          if (p is Map<String, dynamic>) BillingPlan.fromJson(p),
      ],
      planId: current['plan_id'] as String?,
      planName: current['plan_name'] as String?,
      until: DateTime.tryParse(current['until'] as String? ?? '')?.toLocal(),
      canceled: current['canceled'] == true,
      limits: PlanLimits(
        localQuotaBytes: _int(current['local_quota_bytes']),
        maxDevices: _int(current['max_devices']),
        maxItems: _int(current['max_items']),
        maxShareExpiresHours: _int(current['max_share_expires_hours']),
        maxTeams: _int(current['max_teams']),
      ),
      usage: BillingUsage.fromJson(
        json['usage'] as Map<String, dynamic>? ?? const {},
      ),
      canManage: json['can_manage'] == true,
    );
  }

  /// Plans the account could buy now.
  List<BillingPlan> get upgrades =>
      plans.where((p) => p.providers.isNotEmpty && p.id != planId).toList();
}
