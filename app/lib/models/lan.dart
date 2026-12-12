/// No-account LAN sharing: nearby devices and offers (see p2p-core `lan.rs`).
library;

/// Who may send files to this device.
enum LanVisibility {
  off,
  tenMinutes,
  everyone;

  Map<String, dynamic> toJson() => switch (this) {
    LanVisibility.off => {'mode': 'off'},
    LanVisibility.tenMinutes => {'mode': 'everyone_for', 'minutes': 10},
    LanVisibility.everyone => {'mode': 'everyone'},
  };

  static LanVisibility parse(String? name) =>
      LanVisibility.values.where((v) => v.name == name).firstOrNull ??
      LanVisibility.off;
}

class LanPeer {
  final String nodeId;
  final String name;
  final List<String> addrs;

  const LanPeer({
    required this.nodeId,
    required this.name,
    this.addrs = const [],
  });

  factory LanPeer.fromJson(Map<String, dynamic> json) => LanPeer(
    nodeId: json['node_id'] as String,
    name: json['name'] as String? ?? '',
    addrs: (json['addrs'] as List<dynamic>? ?? const []).cast<String>(),
  );

  Map<String, dynamic> toJson() => {
    'node_id': nodeId,
    'name': name,
    'addrs': addrs,
  };
}

class LanFileOffer {
  final String itemId;
  final String name;
  final int size;

  const LanFileOffer({
    required this.itemId,
    required this.name,
    required this.size,
  });

  factory LanFileOffer.fromJson(Map<String, dynamic> json) => LanFileOffer(
    itemId: json['item_id'] as String,
    name: json['name'] as String? ?? '',
    size: (json['size'] as num?)?.toInt() ?? 0,
  );
}

class LanOffer {
  final String offerId;
  final String fromNodeId;
  final String senderName;
  final List<LanFileOffer> files;

  const LanOffer({
    required this.offerId,
    required this.fromNodeId,
    required this.senderName,
    required this.files,
  });

  int get totalSize => files.fold(0, (sum, f) => sum + f.size);

  factory LanOffer.fromJson(Map<String, dynamic> json) => LanOffer(
    offerId: json['offer_id'] as String,
    fromNodeId: json['from_node_id'] as String? ?? '',
    senderName: json['sender_name'] as String? ?? '',
    files: (json['files'] as List<dynamic>? ?? const [])
        .map((f) => LanFileOffer.fromJson(f as Map<String, dynamic>))
        .toList(),
  );
}

class LanSendResult {
  final String sendId;

  /// 'accepted' or 'declined'; null when the send failed.
  final String? outcome;
  final String? error;

  const LanSendResult({required this.sendId, this.outcome, this.error});

  factory LanSendResult.fromJson(Map<String, dynamic> json) => LanSendResult(
    sendId: json['send_id'] as String,
    outcome: json['outcome'] as String?,
    error: json['error'] as String?,
  );
}

class LanPoll {
  final bool visible;
  final List<LanPeer> peers;
  final List<LanOffer> offers;
  final List<LanSendResult> sends;

  const LanPoll({
    this.visible = false,
    this.peers = const [],
    this.offers = const [],
    this.sends = const [],
  });

  factory LanPoll.fromJson(Map<String, dynamic> json) => LanPoll(
    visible: json['visible'] as bool? ?? false,
    peers: (json['peers'] as List<dynamic>? ?? const [])
        .map((p) => LanPeer.fromJson(p as Map<String, dynamic>))
        .toList(),
    offers: (json['offers'] as List<dynamic>? ?? const [])
        .map((o) => LanOffer.fromJson(o as Map<String, dynamic>))
        .toList(),
    sends: (json['sends'] as List<dynamic>? ?? const [])
        .map((s) => LanSendResult.fromJson(s as Map<String, dynamic>))
        .toList(),
  );
}
