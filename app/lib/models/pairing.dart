/// Signing in by scanning a code on a signed-in device (`crate::pairing`).
library;

/// A sign-in request opened by a new device, shown as a QR code and a
/// 6-digit code for a signed-in device to approve.
class PairStart {
  final String id;
  final String pollKey;
  final String approveKey;
  final String code;
  final int expiresIn;

  const PairStart({
    required this.id,
    required this.pollKey,
    required this.approveKey,
    required this.code,
    required this.expiresIn,
  });

  factory PairStart.fromJson(Map<String, dynamic> json) => PairStart(
        id: json['id'] as String,
        pollKey: json['poll_key'] as String,
        approveKey: json['approve_key'] as String,
        code: json['code'] as String,
        expiresIn: (json['expires_in'] as num?)?.toInt() ?? 120,
      );

  /// What the QR code holds: the server too, so the scanner knows where to approve.
  String link(String serverUrl) => Uri(
        scheme: 'dropdrawer',
        host: 'pair',
        queryParameters: {
          'server': serverUrl.trim().replaceFirst(RegExp(r'/+$'), ''),
          'id': id,
          's': approveKey,
        },
      ).toString();
}

/// The device asking to sign in, shown before approving it.
class PairInfo {
  final String deviceName;
  final String platform;
  final int expiresIn;

  /// The new device's encryption public key, if it sent one.
  final String? e2eePublicKey;

  const PairInfo({required this.deviceName, required this.platform, required this.expiresIn, this.e2eePublicKey});

  factory PairInfo.fromJson(Map<String, dynamic> json) => PairInfo(
        deviceName: json['device_name'] as String? ?? '',
        platform: json['platform'] as String? ?? '',
        expiresIn: (json['expires_in'] as num?)?.toInt() ?? 0,
        e2eePublicKey: json['e2ee_public_key'] as String?,
      );
}

/// Which request to approve: from a scanned link or a typed code.
class PairTarget {
  final String? id;
  final String? approveKey;
  final String? code;

  /// Server named in a scanned link.
  final String? server;

  const PairTarget._({this.id, this.approveKey, this.code, this.server});

  factory PairTarget.code(String code) =>
      PairTarget._(code: code.replaceAll(RegExp(r'\D'), ''));

  static PairTarget? parseLink(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme != 'dropdrawer' || uri.host != 'pair') return null;
    final id = uri.queryParameters['id'];
    final key = uri.queryParameters['s'];
    if (id == null || id.isEmpty || key == null || key.isEmpty) return null;
    return PairTarget._(id: id, approveKey: key, server: uri.queryParameters['server']);
  }

  Map<String, String> toJson() =>
      code != null ? {'code': code!} : {'id': id!, 'approve_key': approveKey!};
}

/// The pairing request expired or was already used.
class PairingExpiredException implements Exception {
  const PairingExpiredException();
}
