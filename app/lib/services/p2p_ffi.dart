import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'crash_reports.dart';

typedef _StrInOutNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _StrInOutDart = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _VoidToStrNative = Pointer<Utf8> Function();
typedef _VoidToStrDart = Pointer<Utf8> Function();
typedef _FreeStrNative = Void Function(Pointer<Utf8>);
typedef _FreeStrDart = void Function(Pointer<Utf8>);

// Worker isolates do not own the signed-in user's consent or Sentry hub.
// Re-emit only the stable panic code in the calling isolate.
Future<T> _runNativeWorker<T>(T Function() run) async {
  try {
    return await Isolate.run(run);
  } on StateError catch (error) {
    if (error.message == 'p2p_native_panic') {
      CrashReports.capture(CrashSource.p2p);
    }
    rethrow;
  }
}

class LocalNodeInfo {
  final String nodeId;
  final String? relayUrl;
  final List<String> directAddrs;
  final Map<String, String> readyFiles;

  LocalNodeInfo({
    required this.nodeId,
    this.relayUrl,
    required this.directAddrs,
    this.readyFiles = const {},
  });

  factory LocalNodeInfo.fromJson(Map<String, dynamic> json) => LocalNodeInfo(
        nodeId: json['node_id'] as String,
        readyFiles: Map<String, String>.from(json['ready_files'] as Map? ?? {}),
        relayUrl: json['relay_url'] as String?,
        directAddrs: (json['direct_addrs'] as List<dynamic>? ?? [])
            .map((e) => e.toString())
            .toList(),
      );
}

class RegisteredP2pFile {
  final String itemId;
  final String path;
  final int size;
  final String blake3Hash;

  RegisteredP2pFile({
    required this.itemId,
    required this.path,
    required this.size,
    required this.blake3Hash,
  });

  factory RegisteredP2pFile.fromJson(Map<String, dynamic> json) =>
      RegisteredP2pFile(
        itemId: json['item_id'] as String,
        path: json['path'] as String,
        size: (json['size'] as num).toInt(),
        blake3Hash: json['blake3_hash'] as String,
      );
}

/// FFI bridge to the shared Rust `iroh` P2P engine (`libdropdrawer_p2p`).
/// Gracefully degrades if the native library hasn't been compiled for the current target yet.
class P2pFfiBridge {
  DynamicLibrary? _lib;
  _StrInOutDart? _start;
  _VoidToStrDart? _nodeInfo;
  _StrInOutDart? _registerFile;
  _StrInOutDart? _authorizeToken;
  _StrInOutDart? _prepareBrowserShare;
  _StrInOutDart? _unregisterFile;
  _StrInOutDart? _downloadFile;
  _StrInOutDart? _cancelTransfer;
  _VoidToStrDart? _pollEvents;
  _VoidToStrDart? _shutdown;
  _FreeStrDart? _freeString;
  _StrInOutDart? _lanConfigure;
  _VoidToStrDart? _lanPoll;
  _StrInOutDart? _lanSend;
  _StrInOutDart? _lanRespond;
  _StrInOutDart? _e2ee;

  bool get isAvailable => _lib != null;

  /// Older native libraries have no end-to-end encryption.
  bool get supportsE2ee => _e2ee != null;

  /// Older native libraries have no LAN sharing.
  bool get supportsLan => _lanPoll != null;
  bool get supportsBrowserShare => _prepareBrowserShare != null;

  bool loadLibrary() {
    if (_lib != null) return true;
    final candidates = _candidatePaths();
    for (final candidate in candidates) {
      try {
        _lib = candidate == '__PROCESS__'
            ? DynamicLibrary.process()
            : DynamicLibrary.open(candidate);
        _bindSymbols(_lib!);
        return true;
      } catch (_) {
        _lib = null;
      }
    }
    return false;
  }

  List<String> _candidatePaths() {
    if (Platform.isIOS) {
      return ['__PROCESS__'];
    }
    if (Platform.isMacOS) {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      return [
        // Bundled inside .app/Contents/Frameworks/
        p.normalize(p.join(exeDir, '..', 'Frameworks', 'libdropdrawer_p2p.dylib')),
        'libdropdrawer_p2p.dylib',
        // Workspace dev builds
        p.normalize(p.join(Directory.current.path, '..', 'target', 'release', 'libdropdrawer_p2p.dylib')),
        p.normalize(p.join(Directory.current.path, '..', 'target', 'debug', 'libdropdrawer_p2p.dylib')),
        p.normalize(p.join(Directory.current.path, 'target', 'release', 'libdropdrawer_p2p.dylib')),
        p.normalize(p.join(Directory.current.path, 'target', 'debug', 'libdropdrawer_p2p.dylib')),
      ];
    }
    if (Platform.isWindows) {
      return [
        p.join(p.dirname(Platform.resolvedExecutable), 'dropdrawer_p2p.dll'),
        'dropdrawer_p2p.dll',
        p.normalize(p.join(Directory.current.path, '..', 'target', 'release', 'dropdrawer_p2p.dll')),
        p.normalize(p.join(Directory.current.path, '..', 'target', 'debug', 'dropdrawer_p2p.dll')),
      ];
    }
    if (Platform.isLinux) {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      return [
        // Flutter's Linux bundle keeps shared libraries in `lib/` next to the
        // executable; dlopen by bare name would not look there.
        p.join(exeDir, 'lib', 'libdropdrawer_p2p.so'),
        'libdropdrawer_p2p.so',
        p.normalize(p.join(Directory.current.path, '..', 'target', 'release', 'libdropdrawer_p2p.so')),
        p.normalize(p.join(Directory.current.path, '..', 'target', 'debug', 'libdropdrawer_p2p.so')),
      ];
    }
    return [
      'libdropdrawer_p2p.so',
      p.normalize(p.join(Directory.current.path, '..', 'target', 'release', 'libdropdrawer_p2p.so')),
      p.normalize(p.join(Directory.current.path, '..', 'target', 'debug', 'libdropdrawer_p2p.so')),
    ];
  }

  void _bindSymbols(DynamicLibrary lib) {
    _start = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_start');
    _nodeInfo = lib.lookupFunction<_VoidToStrNative, _VoidToStrDart>('dropdrawer_p2p_node_info');
    _registerFile = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_register_file');
    _authorizeToken = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_authorize_token');
    try {
      _prepareBrowserShare = lib.lookupFunction<_StrInOutNative, _StrInOutDart>(
        'dropdrawer_p2p_prepare_browser_share',
      );
    } on ArgumentError {
      _prepareBrowserShare = null;
    }
    _unregisterFile = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_unregister_file');
    _downloadFile = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_download_file');
    _cancelTransfer = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_cancel_transfer');
    _pollEvents = lib.lookupFunction<_VoidToStrNative, _VoidToStrDart>('dropdrawer_p2p_poll_events');
    _shutdown = lib.lookupFunction<_VoidToStrNative, _VoidToStrDart>('dropdrawer_p2p_shutdown');
    _freeString = lib.lookupFunction<_FreeStrNative, _FreeStrDart>('dropdrawer_p2p_free_string');
    try {
      _lanConfigure = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_lan_configure');
      _lanPoll = lib.lookupFunction<_VoidToStrNative, _VoidToStrDart>('dropdrawer_p2p_lan_poll');
      _lanSend = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_lan_send');
      _lanRespond = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_lan_respond');
    } on ArgumentError {
      _lanConfigure = _lanPoll = _lanSend = _lanRespond = null;
    }
    try {
      _e2ee = lib.lookupFunction<_StrInOutNative, _StrInOutDart>('dropdrawer_p2p_e2ee');
    } on ArgumentError {
      _e2ee = null;
    }
  }

  /// One end-to-end encryption operation (`{"op": …}`, see
  /// `crates/p2p-core/src/ffi/e2ee.rs`). Fast key operations only: files go
  /// through [e2eeInWorker] so they don't block the UI.
  Map<String, dynamic> e2ee(Map<String, dynamic> request) =>
      _callJson(_e2ee!, request)['data'] as Map<String, dynamic>;

  /// Runs [e2ee] on a background isolate (file encryption, decryption).
  Future<Map<String, dynamic>> e2eeInWorker(Map<String, dynamic> request) =>
      _runNativeWorker(() => _e2eeInWorker(request));

  /// Sets who may send to this device and whether to browse for (and, while
  /// visible, announce to) nearby devices. Returns whether it is visible.
  bool lanConfigure(Map<String, dynamic> request) =>
      _callJson(_lanConfigure!, request)['data'] as bool? ?? false;

  Map<String, dynamic> lanPoll() =>
      _decodeAndFree(_lanPoll!())['data'] as Map<String, dynamic>? ?? const {};

  /// Offers files; the outcome arrives in a later [lanPoll] under this id.
  String lanSend(Map<String, dynamic> request) => _callJson(_lanSend!, request)['data'] as String;

  /// `inbox` null declines.
  void lanRespond(String offerId, String? inbox) =>
      _callJson(_lanRespond!, {'offer_id': offerId, 'inbox': inbox});

  Map<String, dynamic> _decodeAndFree(Pointer<Utf8> ptr) {
    final text = ptr.toDartString();
    _freeString!(ptr);
    final decoded = jsonDecode(text) as Map<String, dynamic>;
    if (decoded['ok'] != true) {
      if (decoded['error'] == 'p2p_native_panic') {
        CrashReports.capture(CrashSource.p2p);
      }
      throw StateError(decoded['error']?.toString() ?? 'Unknown P2P FFI error');
    }
    return decoded;
  }

  Map<String, dynamic> _callJson(_StrInOutDart fn, Map<String, dynamic> body) {
    final cStr = jsonEncode(body).toNativeUtf8();
    try {
      final outPtr = fn(cStr);
      return _decodeAndFree(outPtr);
    } finally {
      malloc.free(cStr);
    }
  }

  LocalNodeInfo start({
    required String dataDir,
    String? customRelayUrl,
    bool disableRelay = false,
    String? logDir,
  }) {
    final res = _callJson(_start!, {
      'data_dir': dataDir,
      'custom_relay_url': customRelayUrl,
      'disable_relay': disableRelay,
      'log_dir': ?logDir,
    });
    return LocalNodeInfo.fromJson(res['data'] as Map<String, dynamic>);
  }

  LocalNodeInfo nodeInfo() {
    final res = _decodeAndFree(_nodeInfo!());
    return LocalNodeInfo.fromJson(res['data'] as Map<String, dynamic>);
  }

  RegisteredP2pFile registerFile(String itemId, String path) {
    final res = _callJson(_registerFile!, {'item_id': itemId, 'path': path});
    return RegisteredP2pFile.fromJson(res['data'] as Map<String, dynamic>);
  }

  Future<String> prepareBrowserShare(Map<String, dynamic> request) =>
      _runNativeWorker(() => _prepareBrowserShareInWorker(request));

  void authorizeToken({
    required String itemId,
    required String token,
    required String expiresAtIso,
    String? requesterNodeId,
  }) {
    _callJson(_authorizeToken!, {
      'item_id': itemId,
      'token': token,
      'expires_at': expiresAtIso,
      'requester_node_id': ?requesterNodeId,
    });
  }

  void unregisterFile(String itemId) {
    final cStr = itemId.toNativeUtf8();
    try {
      _decodeAndFree(_unregisterFile!(cStr));
    } finally {
      malloc.free(cStr);
    }
  }

  String downloadFile({
    required String itemId,
    required String remoteNodeId,
    String? remoteRelayUrl,
    required List<String> remoteDirectAddrs,
    required String transferToken,
    required String destPath,
    bool skipLegacyResume = false,
    String? replicaHash,
  }) {
    final result = _callJson(_downloadFile!, {
      'item_id': itemId,
      'remote_node_id': remoteNodeId,
      'remote_relay_url': remoteRelayUrl,
      'remote_direct_addrs': remoteDirectAddrs,
      'transfer_token': transferToken,
      'dest_path': destPath,
      'skip_legacy_resume': skipLegacyResume,
      'replica_hash': ?replicaHash,
    });
    return result['data'] as String;
  }

  void cancelTransfer(String transferId) {
    final id = transferId.toNativeUtf8();
    try {
      _decodeAndFree(_cancelTransfer!(id));
    } finally {
      malloc.free(id);
    }
  }

  List<Map<String, dynamic>> pollEvents() {
    if (_pollEvents == null) return const [];
    final res = _decodeAndFree(_pollEvents!());
    final list = res['data'] as List<dynamic>? ?? const [];
    return list.cast<Map<String, dynamic>>();
  }

  void shutdown() {
    if (_shutdown != null) {
      try {
        _decodeAndFree(_shutdown!());
      } catch (_) {}
    }
  }
}

Map<String, dynamic> _e2eeInWorker(Map<String, dynamic> request) {
  final bridge = P2pFfiBridge();
  if (!bridge.loadLibrary() || !bridge.supportsE2ee) {
    throw StateError('End-to-end encryption is unavailable');
  }
  return bridge.e2ee(request);
}

String _prepareBrowserShareInWorker(Map<String, dynamic> request) {
  final bridge = P2pFfiBridge();
  if (!bridge.loadLibrary() || !bridge.supportsBrowserShare) {
    throw StateError('Browser share is unavailable');
  }
  return bridge._callJson(bridge._prepareBrowserShare!, request)['data']
      as String;
}
