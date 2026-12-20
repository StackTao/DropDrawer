import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as signing;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pub_semver/pub_semver.dart';

/// Where this build is distributed. Only `direct` builds (GitHub releases and
/// the website) update themselves; store builds leave updates to the store.
/// Set with `--dart-define=DROPDRAWER_CHANNEL=play|appstore|msstore|flathub`.
abstract final class ReleaseChannel {
  static const current = String.fromEnvironment('DROPDRAWER_CHANNEL', defaultValue: 'direct');

  static bool updatesInApp([String channel = current]) => channel == 'direct';
}

/// How the Linux app was installed, which decides the update package.
enum LinuxInstall {
  /// Running from an AppImage (`APPIMAGE` is set): replaced by the new one.
  appImage,

  /// The unpacked tarball in a folder of the user's own (`install.sh` puts it
  /// in ~/.local/lib/dropdrawer): swapped for the new tarball's folder.
  bundle,

  /// Anywhere else (a system package, a read-only location): no in-app update.
  none;

  @visibleForTesting
  static LinuxInstall? debugOverride;

  static LinuxInstall get current => debugOverride ?? _detected;
  static final LinuxInstall _detected = detect(
    environment: Platform.environment,
    executable: Platform.resolvedExecutable,
  );

  @visibleForTesting
  static LinuxInstall detect({
    required Map<String, String> environment,
    required String executable,
  }) {
    // Flathub delivers Flatpak updates; the sandbox cannot replace itself.
    if (environment.containsKey('FLATPAK_ID')) {
      return LinuxInstall.none;
    }
    final appImagePath = environment['APPIMAGE'];
    if (appImagePath != null && p.isAbsolute(appImagePath)) {
      return LinuxInstall.appImage;
    }
    final home = environment['HOME'];
    if (home == null || home.isEmpty || !p.isWithin(home, executable)) {
      return LinuxInstall.none;
    }
    // A Flutter bundle keeps its engine data next to the executable.
    final icu = p.join(p.dirname(executable), 'data', 'icudtl.dat');
    return File(icu).existsSync() ? LinuxInstall.bundle : LinuxInstall.none;
  }
}

/// Platforms that can install an update package themselves. iOS is absent on
/// purpose: the App Store and TestFlight deliver their own updates.
enum UpdatePlatform {
  macosArm64,
  macosX64,
  windowsX64,
  linuxX64,
  linuxArm64,
  androidArm64,
  androidArm,
  unsupported;

  static UpdatePlatform get current =>
      ReleaseChannel.updatesInApp() ? _forAbi : unsupported;

  static UpdatePlatform get _forAbi => switch (Abi.current()) {
    Abi.macosArm64 => macosArm64,
    Abi.macosX64 => macosX64,
    Abi.windowsX64 => windowsX64,
    Abi.linuxX64 when LinuxInstall.current != LinuxInstall.none => linuxX64,
    Abi.linuxArm64 when LinuxInstall.current != LinuxInstall.none => linuxArm64,
    Abi.androidArm64 => androidArm64,
    Abi.androidArm => androidArm,
    _ => unsupported,
  };

  bool get isMacOS => this == macosArm64 || this == macosX64;

  bool get isDesktop =>
      isMacOS || this == windowsX64 || this == linuxX64 || this == linuxArm64;

  List<String> get assetNames => switch (this) {
    macosArm64 => const ['DropDrawer-macOS-arm64.dmg', 'DropDrawer-macOS.dmg'],
    macosX64 => const ['DropDrawer-macOS-x64.dmg'],
    windowsX64 => const ['DropDrawer-Windows-x64-Setup.exe'],
    linuxX64 => _linuxAssets('x64'),
    linuxArm64 => _linuxAssets('arm64'),
    // An arm64 install from the split APK has a higher version code than the
    // universal APK, so it must keep updating from the split APK.
    androidArm64 => const [
      'DropDrawer-Android-arm64.apk',
      'DropDrawer-Android-universal.apk',
    ],
    androidArm => const ['DropDrawer-Android-universal.apk'],
    unsupported => const [],
  };

  static List<String> _linuxAssets(String arch) => switch (LinuxInstall.current) {
    LinuxInstall.appImage => ['DropDrawer-Linux-$arch.AppImage'],
    LinuxInstall.bundle => ['DropDrawer-Linux-$arch.tar.gz'],
    LinuxInstall.none => const [],
  };
}

/// The version this build reports, and whether it is a tagged release build.
///
/// Only release builds take part in updates. A build made without
/// `--dart-define=DROPDRAWER_RELEASE_TAG=vX.Y.Z[-pre]` (local development, an
/// untagged CI run) cannot tell which release it corresponds to: `0.1.0` would
/// otherwise rank above every `0.1.0-preview.N` and never be offered one.
class InstalledBuild {
  final Version? version;
  final bool isRelease;

  const InstalledBuild(this.version, {required this.isRelease});

  static const _tag = String.fromEnvironment('DROPDRAWER_RELEASE_TAG');

  static InstalledBuild fromPackage(PackageInfo info, {String releaseTag = _tag}) {
    final base = AppUpdateService.parseVersion(info.version);
    final tagged = AppUpdateService.parseVersion(releaseTag);
    if (base == null || tagged == null) {
      return InstalledBuild(base, isRelease: false);
    }
    final sameRelease = (tagged.major, tagged.minor, tagged.patch) ==
        (base.major, base.minor, base.patch);
    return InstalledBuild(
      sameRelease ? tagged : base,
      isRelease: sameRelease,
    );
  }
}

class AppUpdate {
  final Version version;
  final Uri releasePage;
  final ReleaseAsset package;

  final bool manualOnly;

  const AppUpdate(this.version, this.releasePage, this.package, {this.manualOnly = false});
}

class ReleaseAsset {
  final String name;
  final Uri url;
  final int size;
  final String sha256Digest;
  final Uri? mirrorUrl;
  final bool hasNextSignature;

  const ReleaseAsset(
    this.name,
    this.url,
    this.size,
    this.sha256Digest, {
    this.mirrorUrl,
    this.hasNextSignature = false,
  });
}

/// Why a check or download failed, in terms a person can act on.
enum UpdateFailure { offline, rateLimited, unavailable, corrupted }

class UpdateException implements Exception {
  final UpdateFailure reason;
  final DateTime? retryAfter;

  const UpdateException(this.reason, {this.retryAfter});

  @override
  String toString() => 'UpdateException($reason)';
}

typedef UpdateCheck = ({AppUpdate? update, bool hasNewerRelease});

class AppUpdateService {
  static const _repo = '/StackTao/DropDrawer/releases';
  static const cacheFolder = 'dropdrawer-updates';
  static const _timeout = Duration(seconds: 20);
  static const _mirrorTimeout = Duration(seconds: 6);
  static const _mirrorHost = 'drop.stacktao.cn';
  static const _mirrorPath = '/api/updates/download/';
  static const _assetHosts = {
    'github.com',
    'release-assets.githubusercontent.com',
    'objects.githubusercontent.com',
  };
  static final _mirrorReleases = Uri.https(_mirrorHost, '/api/updates/releases.json');
  static final _releases = Uri.https('api.github.com', '/repos$_repo', {
    'per_page': '20',
  });
  static final releasesPage = Uri.https('github.com', _repo);
  static final _sha256Digest = RegExp(r'^sha256:([a-f0-9]{64})$');
  static final _safeTag = RegExp(r'^[A-Za-z0-9.+-]+$');

  final String releasePublicKey;
  final http.Client _http;
  final Future<Directory> Function() _tempDir;

  AppUpdateService({http.Client? client, Future<Directory> Function()? tempDir,
      this.releasePublicKey = const String.fromEnvironment('DROPDRAWER_UPDATE_PUBLIC_KEY')})
      : _http = client ?? http.Client(),
        _tempDir = tempDir ?? (Platform.isLinux ? getApplicationCacheDirectory : getTemporaryDirectory);

  void close() => _http.close();

  static Version? parseVersion(String raw) {
    if (raw.isEmpty) return null;
    try {
      final version = Version.parse(raw.replaceFirst(RegExp(r'^v'), ''));
      // Build metadata (+N) never orders releases.
      return Version(
        version.major,
        version.minor,
        version.patch,
        pre: version.isPreRelease ? version.preRelease.join('.') : null,
      );
    } on FormatException {
      return null;
    }
  }

  static bool _validMirrorRelease(dynamic row) {
    if (row is! Map || row['draft'] == true) return false;
    final tag = row['tag_name'];
    final assets = row['assets'];
    if (tag is! String || parseVersion(tag) == null || assets is! List) return false;
    return assets.any((asset) =>
        asset is Map &&
        asset['name'] is String &&
        asset['size'] is int &&
        asset['size'] > 0 &&
        _sha256Digest.hasMatch(asset['digest']?.toString() ?? ''));
  }

  Future<List<dynamic>> _releaseRows() async {
    try {
      final response = await _http.get(_mirrorReleases).timeout(_mirrorTimeout);
      if (response.statusCode == 200) {
        final rows = jsonDecode(response.body);
        if (rows is List && rows.isNotEmpty && rows.every(_validMirrorRelease)) {
          return rows;
        }
      }
    } on Exception {
      // A missing, malformed or unreachable mirror must not block updates.
    }
    return _githubRows();
  }

  Future<List<dynamic>> _githubRows() async {
    final http.Response response;
    try {
      response = await _http
          .get(_releases, headers: {'Accept': 'application/vnd.github+json'})
          .timeout(_timeout);
    } on TimeoutException {
      throw const UpdateException(UpdateFailure.offline);
    } on SocketException {
      throw const UpdateException(UpdateFailure.offline);
    } on http.ClientException {
      throw const UpdateException(UpdateFailure.offline);
    }
    if (response.statusCode == 403 || response.statusCode == 429) {
      throw UpdateException(
        UpdateFailure.rateLimited,
        retryAfter: _rateLimitReset(response.headers),
      );
    }
    if (response.statusCode != 200) {
      throw const UpdateException(UpdateFailure.unavailable);
    }

    final Object? rows;
    try {
      rows = jsonDecode(response.body);
    } on FormatException {
      throw const UpdateException(UpdateFailure.unavailable);
    }
    if (rows is! List<dynamic>) throw const UpdateException(UpdateFailure.unavailable);
    return rows;
  }

  static final _rolloutMarker = RegExp(r'^DropDrawer-Rollout:\s*(\d{1,3})\s*%?\s*$', multiLine: true);

  /// The share of installs (0–100) a release is offered to: the mirror's
  /// `rollout` field, or a `DropDrawer-Rollout: 25%` line in the release notes.
  static int rolloutPercent(Map<String, dynamic> row) {
    final field = row['rollout_percent'] ?? row['rollout'];
    if (field is int) return field.clamp(0, 100);
    final body = row['body'];
    final match = body is String ? _rolloutMarker.firstMatch(body) : null;
    return match == null ? 100 : int.parse(match.group(1)!).clamp(0, 100);
  }

  /// Where this install falls (0–99) for [tag]. A new release reshuffles the
  /// buckets, so the same installs are not always first.
  static int rolloutBucket(String installId, String tag) {
    final digest = sha256.convert(utf8.encode('$installId:$tag')).bytes;
    return ((digest[0] << 8) | digest[1]) % 100;
  }

  /// Finds the newest installable release. With [installId] (automatic
  /// checks) releases still rolling out are offered only to their share of
  /// installs; a manual check (no id) sees every release.
  Future<UpdateCheck> check(Version installed, UpdatePlatform platform, {String? installId}) async {
    final rows = await _releaseRows();
    final releases = <({String tag, Version version, List<dynamic> assets})>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic> || row['draft'] == true) continue;
      if (row['channel'] != null && row['channel'] != 'direct') continue;
      final tag = row['tag_name'];
      final assets = row['assets'];
      if (tag is! String || assets is! List<dynamic> || !_safeTag.hasMatch(tag)) {
        continue;
      }
      final version = parseVersion(tag);
      if (version == null || version <= installed) continue;
      if (installId != null) {
        final percent = rolloutPercent(row);
        if (percent < 100 && rolloutBucket(installId, tag) >= percent) continue;
      }
      releases.add((tag: tag, version: version, assets: assets));
    }
    releases.sort((a, b) => b.version.compareTo(a.version));

    for (final release in releases) {
      for (final name in platform.assetNames) {
        final asset = _findAsset(release.tag, name, release.assets);
        if (asset == null) continue;
        // An unsigned release can be announced, but cannot be installed in-app.
        final manualOnly = _requiresSignature(name) && (releasePublicKey.isEmpty ||
            !release.assets.any((a) => a is Map && a['name'] == '$name.sig' && a['size'] == 64));
        final page = Uri.https('github.com', '$_repo/tag/${release.tag}');
        return (
          update: AppUpdate(release.version, page, asset, manualOnly: manualOnly),
          hasNewerRelease: true,
        );
      }
    }
    return (update: null, hasNewerRelease: releases.isNotEmpty);
  }

  static DateTime? _rateLimitReset(Map<String, String> headers) {
    final reset = int.tryParse(headers['x-ratelimit-reset'] ?? '');
    if (reset != null) {
      return DateTime.fromMillisecondsSinceEpoch(reset * 1000);
    }
    final after = int.tryParse(headers['retry-after'] ?? '');
    return after == null ? null : DateTime.now().add(Duration(seconds: after));
  }

  ReleaseAsset? _findAsset(String tag, String name, List<dynamic> assets) {
    for (final asset in assets) {
      if (asset is! Map<String, dynamic> || asset['name'] != name) continue;
      final size = asset['size'];
      final digest = _sha256Digest.firstMatch(
        asset['digest']?.toString() ?? '',
      );
      if (size is! int || size <= 0 || digest == null) continue;
      return ReleaseAsset(
        name,
        Uri.https('github.com', '$_repo/download/$tag/$name'),
        size,
        digest.group(1)!,
        hasNextSignature: assets.any((a) => a is Map && a['name'] == '$name.next.sig' && a['size'] == 64),
        mirrorUrl: Uri.https(_mirrorHost, '$_mirrorPath$tag/$name'),
      );
    }
    return null;
  }

  static bool _requiresSignature(String name) =>
      name.startsWith('DropDrawer-Windows-') || name.startsWith('DropDrawer-Linux-');

  Future<List<int>> _readSignature(Uri url, String suffix) async {
    final response = await _openAsset(url.replace(path: '${url.path}$suffix'));
    final timeout = url.host == _mirrorHost ? _mirrorTimeout : _timeout;
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(timeout)) {
      if (bytes.length + chunk.length > 64) {
        throw const UpdateException(UpdateFailure.corrupted);
      }
      bytes.addAll(chunk);
    }
    if (bytes.length != 64) throw const UpdateException(UpdateFailure.corrupted);
    return bytes;
  }

  Future<List<int>> _downloadSignature(ReleaseAsset asset, String suffix) async {
    final mirror = asset.mirrorUrl;
    if (mirror != null) {
      try {
        return await _readSignature(mirror, suffix);
      } on UpdateException {
        rethrow;
      } on Exception {
        // The mirror may still be syncing. Verify the GitHub copy with the same key.
      }
    }
    return _readSignature(asset.url, suffix);
  }

  /// The pinned Ed25519 keys, comma-separated so a release can trust the next
  /// signing key before packages are signed with it. A malformed entry is a
  /// build mistake, so it fails verification instead of being skipped.
  static List<List<int>> _pinnedKeys(String raw) {
    final entries = raw.split(',').map((k) => k.trim()).where((k) => k.isNotEmpty).toList();
    if (entries.isEmpty) throw const UpdateException(UpdateFailure.corrupted);
    return [
      for (final entry in entries) _decodeKey(entry),
    ];
  }

  static List<int> _decodeKey(String entry) {
    try {
      final key = base64.decode(entry);
      if (key.length == 32) return key;
    } on FormatException {
      // Reported below as a corrupted configuration.
    }
    throw const UpdateException(UpdateFailure.corrupted);
  }

  Future<void> _verifySignature(ReleaseAsset asset) async {
    if (!_requiresSignature(asset.name)) return;
    final keys = _pinnedKeys(releasePublicKey);
    final tag = asset.url.pathSegments.reversed.elementAt(1);
    final message = utf8.encode('$tag\n${asset.name}\n${asset.sha256Digest}\n');
    for (final suffix in ['.sig', if (asset.hasNextSignature) '.next.sig']) {
      final List<int> signature;
      try {
        signature = await _downloadSignature(asset, suffix);
      } on Exception {
        if (suffix == '.sig' && asset.hasNextSignature) continue;
        rethrow;
      }
      for (final key in keys) {
        final valid = await signing.Ed25519().verify(message, signature: signing.Signature(
          signature, publicKey: signing.SimplePublicKey(key, type: signing.KeyPairType.ed25519),
        ));
        if (valid) return;
      }
    }
    throw const UpdateException(UpdateFailure.corrupted);
  }

  Future<Directory> _cache() async =>
      Directory(p.join((await _tempDir()).path, cacheFolder));

  /// Deletes previously downloaded packages.
  Future<void> clearDownloads() async {
    try {
      final cache = await _cache();
      if (await cache.exists()) await cache.delete(recursive: true);
    } catch (_) {
      // A package still open by an installer is removed next time; a missing
      // temporary directory means there is nothing to clear.
    }
  }

  /// Downloads the package and checks its size and SHA-256 digest.
  Future<File> download(
    AppUpdate update, {
    required void Function(int received, int total) onProgress,
  }) async {
    if (update.manualOnly) throw const UpdateException(UpdateFailure.unavailable);
    final asset = update.package;
    // Only the package being installed is kept on disk.
    await clearDownloads();
    final cache = await _cache();
    await cache.create(recursive: true);
    final folder = await cache.createTemp('package-');
    final file = File(p.join(folder.path, asset.name));
    try {
      await _verifySignature(asset);
      final mirror = asset.mirrorUrl;
      if (mirror != null) {
        try {
          await _saveAsset(file, asset, mirror, onProgress);
          return file;
        } on Exception {
          onProgress(0, asset.size);
        }
      }
      await _saveAsset(file, asset, asset.url, onProgress);
      return file;
    } catch (error) {
      await folder.delete(recursive: true);
      if (error is UpdateException) rethrow;
      if (error is FormatException) {
        throw const UpdateException(UpdateFailure.corrupted);
      }
      throw const UpdateException(UpdateFailure.offline);
    }
  }

  Future<void> _saveAsset(
    File file,
    ReleaseAsset asset,
    Uri url,
    void Function(int, int) onProgress,
  ) async {
    final sink = file.openWrite(mode: FileMode.write);
    try {
      await sink.addStream(_assetBytes(asset, url, onProgress));
    } finally {
      await sink.close();
    }
    final digest = await sha256.bind(file.openRead()).first;
    if (digest.toString() != asset.sha256Digest) {
      throw const UpdateException(UpdateFailure.corrupted);
    }
  }

  Stream<List<int>> _assetBytes(
    ReleaseAsset asset,
    Uri url,
    void Function(int, int) onProgress,
  ) async* {
    final response = await _openAsset(url);
    var received = 0;
    await for (final chunk in response.stream.timeout(_timeout)) {
      received += chunk.length;
      if (received > asset.size) {
        throw const FormatException('Package is larger than its release metadata');
      }
      onProgress(received, asset.size);
      yield chunk;
    }
    if (received != asset.size) {
      throw const FormatException('Incomplete package download');
    }
  }

  Future<http.StreamedResponse> _openAsset(Uri url) async {
    final mirror = url.host == _mirrorHost;
    for (var hop = 0; hop < 5; hop++) {
      final allowed = mirror
          ? url.path.startsWith(_mirrorPath)
          : _assetHosts.contains(url.host);
      if (!_isHttps(url) || !allowed) {
        throw const FormatException('Untrusted release asset URL');
      }
      final request = http.Request('GET', url)..followRedirects = false;
      final timeout = mirror ? _mirrorTimeout : _timeout;
      final response = await _http.send(request).timeout(timeout);
      if (response.statusCode == 200) return response;
      await response.stream.timeout(timeout).drain<void>();
      final location = response.headers['location'];
      if (mirror ||
          ![301, 302, 303, 307, 308].contains(response.statusCode) ||
          location == null) {
        throw HttpException('Release asset HTTP ${response.statusCode}');
      }
      url = url.resolve(location);
    }
    throw const HttpException('Too many release asset redirects');
  }

  static bool _isHttps(Uri url) =>
      url.scheme == 'https' && url.userInfo.isEmpty && url.port == 443;
}
