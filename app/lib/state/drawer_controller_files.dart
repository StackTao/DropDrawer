part of 'drawer_controller.dart';

/// Adding local files, shared payloads, folders and download locations.
extension DrawerFiles on DropDrawerController {
  Future<void> handleIncomingSharePayload(
    List<String> files,
    List<String> texts,
  ) async {
    if (files.isEmpty && texts.isEmpty) return;
    // A restored session can receive Android intents before refreshE2ee.
    final waitingForKeys = windowService.isMobile && isLoggedIn && teamId == null &&
        (e2ee.state.enabled
            ? e2ee.status != E2eeStatus.ready
            : !e2ee.stateKnown && e2ee.serverSupports);
    if (!isLoggedIn || _api == null || deviceId == null || waitingForKeys) {
      _pendingSharedFiles.addAll(files);
      _pendingSharedTexts.addAll(texts);
      if (!waitingForKeys) {
        statusBanner = l10n.sharedContentReceivedItWillSync;
      } else if (e2ee.state.enabled) {
        statusBanner = l10n.e2eeNeedsKey;
      }
      _changed();
      return;
    }
    final api = _api, space = teamId;
    if (files.isNotEmpty) {
      await addFilesToDrawer(files);
    }
    for (final text in texts) {
      if (!identical(_api, api) || space != teamId) return;
      if (text.trim().isNotEmpty) {
        await addTextToDrawer(text);
      }
    }
  }

  Future<void> checkPendingMobileShares() async {
    if (!windowService.isMobile) return;
    final api = _api, space = teamId;
    final payload = await windowService.consumePendingShares();
    if (await windowService.consumePairLink() case final link?) {
      receivePairLink(link);
    }
    if (api != null && (!identical(_api, api) || space != teamId)) return;
    await _drainPendingShares(payload['files'] ?? const [], payload['texts'] ?? const []);
  }

  Future<void> _drainPendingShares([List<String> files = const [], List<String> texts = const []]) async {
    // Shares queued before sign-in or key recovery belong to the personal drawer.
    if (teamId == null && (_pendingSharedFiles.isNotEmpty || _pendingSharedTexts.isNotEmpty)) {
      files = [..._pendingSharedFiles, ...files];
      texts = [..._pendingSharedTexts, ...texts];
      _clearPendingShares();
    }
    await handleIncomingSharePayload(files, texts);
  }

  Future<void> _refreshMobileShareState() async {
    final api = _api;
    await refreshE2ee();
    if (identical(_api, api)) await _drainPendingShares();
  }

  void _clearPendingShares() {
    _pendingSharedFiles.clear();
    _pendingSharedTexts.clear();
  }

  /// Writes a diagnostics report (device details and the local log) and
  /// hands it to the user: the share sheet on phones, the downloads folder
  /// on desktops. Nothing is sent anywhere by itself.
  Future<void> exportDiagnostics() async {
    final log = AppLog.instance;
    try {
      if (log == null) throw StateError('log unavailable');
      final report = log.report({
        'App version': await _appVersion() ?? 'unknown',
        'WebSocket': wsConnected ? 'connected' : 'offline',
        'Signed in': isLoggedIn ? 'yes' : 'no',
        'P2P': p2pReady ? 'ready' : 'not ready',
        'Active transfers': '$activeTransferCount',
      });
      final stamp = DateTime.now()
          .toIso8601String()
          .split('.')
          .first
          .replaceAll(':', '-');
      final name = 'DropDrawer-diagnostics-$stamp.txt';
      if (windowService.isMobile) {
        final file = File(p.join((await getTemporaryDirectory()).path, name));
        await file.writeAsString(report);
        if (!await windowService.shareFilesNative([file.path])) {
          throw StateError('share sheet unavailable');
        }
      } else {
        final dir = await _resolveDownloadDir();
        await Directory(dir).create(recursive: true);
        final file = File(p.join(dir, name));
        await file.writeAsString(report);
        statusBanner = l10n.diagnosticsSaved;
        await windowService.revealInFinder(file.path);
      }
    } catch (e, stack) {
      log?.error(e, stack, context: 'diagnostics');
      statusBanner = l10n.diagnosticsFailed(e);
    }
    _changed();
  }

  Future<void> _addFileToDrawer(
    String rawPath,
    ApiClient api,
    String device,
    String? space,
    List<String> targets,
  ) async {
    String filePath = rawPath;
    String? displayName;

    if (FileSystemEntity.isDirectorySync(rawPath)) {
      final folderName = p.basename(rawPath);
      statusBanner = l10n.packingFolder(folderName);
      _changed();
      try {
        filePath = await _archiveFolderToZip(rawPath);
        displayName = '$folderName.zip';
      } catch (e) {
        if (!identical(_api, api)) return;
        statusBanner = l10n.packingFolderFailed(folderName, e);
        _changed();
        return;
      }
    }

    final file = File(filePath);
    if (!await file.exists()) return;

    final size = await file.length();
    final name = displayName ?? p.basename(filePath);
    final mime = lookupMimeType(filePath) ?? 'application/octet-stream';
    String? thumbBase64;
    final lowerName = name.toLowerCase();
    final isImage =
        mime.startsWith('image/') ||
        lowerName.endsWith('.png') ||
        lowerName.endsWith('.jpg') ||
        lowerName.endsWith('.jpeg') ||
        lowerName.endsWith('.webp') ||
        lowerName.endsWith('.heic') ||
        lowerName.endsWith('.gif');
    if (isImage) {
      thumbBase64 = await windowService.generateThumbnailBase64(filePath);
    }

    if (!identical(_api, api)) return;
    bool shouldRegisterP2p;
    bool shouldAutoCloud;
    String mode;

    if (defaultDropPolicy == 'cloud_cached') {
      shouldRegisterP2p = false;
      shouldAutoCloud = true;
      mode = 'cloud_cached';
    } else if (defaultDropPolicy == 'p2p_only') {
      shouldRegisterP2p = p2pReady;
      shouldAutoCloud = !p2pReady;
      mode = p2pReady ? 'p2p_only' : 'hybrid';
    } else {
      // smart: <= threshold caches to cloud in addition to P2P; larger files stay P2P-only.
      shouldRegisterP2p = p2pReady;
      shouldAutoCloud = (size <= autoCloudThresholdBytes) || !p2pReady;
      mode = shouldAutoCloud ? 'hybrid' : 'p2p_only';
    }
    if (shouldAutoCloud && !canUploadToCloud) {
      // The administrator turned cloud uploads off: fall back to P2P only.
      shouldAutoCloud = false;
      shouldRegisterP2p = p2pReady;
      mode = 'p2p_only';
      statusBanner = l10n.cloudUploadsAreTurnedOffOn;
    }

    try {
      if (windowService.isAndroid) {
        filePath = await windowService.retainAndroidImport(filePath);
        if (!identical(_api, api)) return;
      }
      final sealed = _sealFileItem(size, thumbBase64, name, space);
      // An encrypted name stays on this device; the server keeps a placeholder.
      final created = e2ee.readable(await api.createItem(
        deviceId: device,
        kind: 'file',
        name: sealed.record?.sealedName == null ? name : SealedFileName.value,
        size: sealed.size,
        mimeType: sealed.record?.sealedName == null ? mime : null,
        thumbnailBase64: sealed.thumbnail,
        encryption: sealed.record,
        transferMode: mode,
        ttlHours: defaultTtlHours > 0 ? defaultTtlHours : null,
        targetDeviceIds: targets,
        teamId: space,
      ));

      if (!identical(_api, api)) return;
      localFilePaths[created.id] = filePath;
      unawaited(_persistLocalFilePaths());
      // Show it now instead of waiting for the server's item_added broadcast.
      if (teamId == space && !items.any((e) => e.id == created.id)) items.insert(0, created);

      if (shouldRegisterP2p) {
        try {
          p2p.registerFile(created.id, filePath);
        } catch (e) {
          statusBanner = l10n.p2pRegisterNotice(e);
        }
      }

      if (shouldAutoCloud) {
        unawaited(cacheItemToCloud(created.id, filePath, sourceItem: created));
      } else {
        statusBanner = l10n.addedP2pOnly(name);
      }
    } catch (e) {
      if (!identical(_api, api)) return;
      statusBanner = l10n.addItemFailed(name, e);
    }
    _changed();
  }

  /// Packs a local folder into a lossless ZIP archive in app cache so it transfers cleanly across all OSes.
  Future<String> _archiveFolderToZip(String folderPath) async {
    final supportDir = await getApplicationSupportDirectory();
    final zipDir = Directory(p.join(supportDir.path, 'folder_archives'));
    await zipDir.create(recursive: true);

    final folderName = p.basename(folderPath);
    final ts = DateTime.now().millisecondsSinceEpoch;
    final outZip = p.join(zipDir.path, '${folderName}_$ts.zip');

    if (Platform.isMacOS) {
      final res = await Process.run('/usr/bin/ditto', [
        '-c',
        '-k',
        '--sequesterRsrc',
        '--keepParent',
        folderPath,
        outZip,
      ]);
      if (res.exitCode != 0) {
        throw StateError('ditto failed: ${res.stderr}');
      }
      return outZip;
    }

    if (Platform.isWindows) {
      final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
      final powershell = p.join(
        systemRoot,
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      );
      if (File(powershell).existsSync()) {
        final res = await Process.run(
          powershell,
          const [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'Add-Type -AssemblyName System.IO.Compression.FileSystem; '
                r'[System.IO.Compression.ZipFile]::CreateFromDirectory('
                r'$env:DROPDRAWER_ZIP_SRC, $env:DROPDRAWER_ZIP_DST, '
                r'[System.IO.Compression.CompressionLevel]::Optimal, '
                r'$true, [System.Text.Encoding]::UTF8)',
          ],
          environment: {
            'DROPDRAWER_ZIP_SRC': folderPath,
            'DROPDRAWER_ZIP_DST': outZip,
          },
        );
        if (res.exitCode == 0 && await File(outZip).exists()) {
          return outZip;
        }
        final partial = File(outZip);
        if (await partial.exists()) await partial.delete();
      }

      // Fallback to Windows built-in bsdtar (explicit System32 path avoids Git Bash GNU tar).
      final systemTar = p.join(systemRoot, 'System32', 'tar.exe');
      if (!File(systemTar).existsSync()) {
        throw StateError('Windows archive utility not found');
      }
      final res = await Process.run(systemTar, [
        '-a',
        '-c',
        '-f',
        outZip,
        '-C',
        p.dirname(folderPath),
        '--',
        folderName,
      ]);
      if (res.exitCode != 0) {
        final partial = File(outZip);
        if (await partial.exists()) await partial.delete();
        throw StateError('tar failed: ${res.stderr}');
      }
      return outZip;
    }

    // Linux and other platforms: the zip CLI when installed, otherwise
    // Python's zipfile module, which most Linux desktops ship and many lack
    // `zip`.
    final parentDir = p.dirname(folderPath);
    // A folder named like "-T…" must not be read as a zip option.
    final source = folderName.startsWith('-') ? './$folderName' : folderName;
    ProcessResult res;
    try {
      res = await Process.run('zip', [
        '-r',
        '-q',
        outZip,
        source,
      ], workingDirectory: parentDir);
    } on ProcessException {
      try {
        res = await Process.run('python3', [
          '-I',
          '-m',
          'zipfile',
          '-c',
          outZip,
          source,
        ], workingDirectory: parentDir);
      } on ProcessException {
        throw StateError(
          'Neither zip nor python3 is available to pack the folder',
        );
      }
    }
    if (res.exitCode != 0) {
      final partial = File(outZip);
      if (await partial.exists()) await partial.delete();
      throw StateError('zip failed: ${res.stderr}');
    }
    return outZip;
  }

  Future<void> _migrateAndroidImports(ApiClient? api, Set<String> paths) async {
    final migrated = <String, String>{};
    for (final path in paths) {
      try {
        final saved = await windowService.retainAndroidImport(path);
        if (!identical(api, _api)) return;
        if (saved != path) migrated[path] = saved;
      } on Exception {
        // If cache or app storage is unavailable, retry with the original path on the next launch.
      }
    }
    if (migrated.isEmpty || !identical(api, _api)) return;
    localFilePaths.updateAll((_, path) => migrated[path] ?? path);
    _pendingCloudUploads.updateAll(
      (_, upload) => (
        path: migrated[upload.path] ?? upload.path,
        storageBackendId: upload.storageBackendId,
      ),
    );
    await _persistLocalFilePaths();
    if (!identical(api, _api)) return;
    await _persistPendingCloudUploads();
  }

  Future<void> _persistLocalFilePaths() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('local_file_paths', jsonEncode(localFilePaths));
    } catch (_) {}
  }

  bool _legacyNameIsShared(DrawerItem item, String destPath) {
    final legacy = p.setExtension(destPath, '.dropdrawer.part');
    final stem = p.basenameWithoutExtension(destPath).toLowerCase();
    return localFilePaths.values.any((path) => p.equals(path, legacy)) ||
        items.any(
          (other) =>
              other.id != item.id &&
              other.kind == 'file' &&
              p
                      .basenameWithoutExtension(_downloadFileName(other.name))
                      .toLowerCase() ==
                  stem,
        );
  }

  String _downloadFileName(String name) =>
      safeDownloadFileName(name, windows: Platform.isWindows);

  Future<String> _resolveDownloadDir() async {
    if (customDownloadDir != null && customDownloadDir!.trim().isNotEmpty) {
      return customDownloadDir!;
    }
    if (Platform.isIOS) {
      final doc = await getApplicationDocumentsDirectory();
      return p.join(doc.path, 'DropDrawer');
    }
    if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        return p.join(ext.path, 'DropDrawer');
      }
    }
    final dl = await getDownloadsDirectory();
    if (dl != null) {
      return p.join(dl.path, 'DropDrawer');
    }
    // Linux finds both folders through the xdg-user-dir tool; without it
    // (minimal installs) the documents lookup throws. ~/Downloads is the XDG
    // default either way.
    final home = Platform.environment['HOME'];
    if (Platform.isLinux && home != null && home.isNotEmpty) {
      return p.join(home, 'Downloads', 'DropDrawer');
    }
    final doc = await getApplicationDocumentsDirectory();
    return p.join(doc.path, 'DropDrawer');
  }

  String _platformName() {
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    return 'web';
  }
}

/// Reduces a drawer item name (which comes from the server) to a single safe
/// file name, so a download can never be written outside the download folder.
@visibleForTesting
String safeDownloadFileName(String name, {required bool windows}) {
  // Keep only the last path segment, whichever separator the sender used.
  var safe = name.split(RegExp(r'[/\\]')).last;
  safe = safe.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '_');
  if (windows) {
    safe = safe
        .replaceAll(RegExp(r'[<>:"|?*]'), '_')
        .replaceFirst(RegExp(r'[. ]+$'), '');
    final stem = safe.split('.').first.trimRight().toUpperCase();
    if (RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])$').hasMatch(stem)) {
      safe = '_$safe';
    }
  }
  if (safe.trim().isEmpty || safe == '.' || safe == '..') return 'download';
  return safe;
}

/// Picks where to save a download named [name] in [dir] without replacing an
/// unrelated file that already has that name: `photo.png` becomes
/// `photo (1).png`, and so on. [previousPath], where this item was saved before,
/// may be reused so re-downloading an item replaces its own earlier copy. A name
/// whose only trace is an unfinished `.dropdrawer.part` is still free, so an
/// interrupted transfer resumes under the same name.
@visibleForTesting
String availableDownloadPath(
  String dir,
  String name, {
  String? previousPath,
  Iterable<String> reserved = const [],
}) {
  String key(String path) => Platform.isMacOS || Platform.isWindows
      ? p.normalize(path).toLowerCase()
      : p.normalize(path);
  final occupied = reserved.map(key).toSet();
  bool usable(String candidate) {
    if (occupied.contains(key(candidate))) return false;
    if (previousPath != null && p.equals(previousPath, candidate)) return true;
    return FileSystemEntity.typeSync(candidate, followLinks: false) ==
        FileSystemEntityType.notFound;
  }

  final preferred = p.join(dir, name);
  if (usable(preferred)) return preferred;
  final stem = p.basenameWithoutExtension(name);
  final ext = p.extension(name);
  for (var i = 1; ; i++) {
    final candidate = p.join(dir, '$stem ($i)$ext');
    if (usable(candidate)) return candidate;
  }
}
