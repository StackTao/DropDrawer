import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../state/drawer_controller.dart';
import 'phone_page.dart';
import 'theme.dart';
import 'update_settings.dart';
import '../l10n/l10n.dart';

part 'preferences_account_dialogs.dart';

TextStyle get _settingDescription => TextStyle(
  fontSize: DrawerStyle.caption,
  color: MacPalette.textSecondary,
);

/// macOS System-Settings style in-drawer Preferences view.
class PreferencesView extends StatefulWidget {
  final DropDrawerController controller;
  final VoidCallback onBack;

  /// Opens the plan page; shown only on servers that sell plans.
  final VoidCallback? onOpenBilling;
  final VoidCallback? onOpenE2ee;

  const PreferencesView({
    super.key,
    required this.controller,
    required this.onBack,
    this.onOpenBilling,
    this.onOpenE2ee,
  });

  @override
  State<PreferencesView> createState() => _PreferencesViewState();
}

class _PreferencesViewState extends State<PreferencesView> {
  String _effectiveDir = '';
  bool _recordingHotkey = false;
  bool _deliverySettingFailed = false;
  String? _hotkeyHint;

  @override
  void initState() {
    super.initState();
    _loadDir();
    widget.controller.windowService.refreshSystemSettings();
    unawaited(widget.controller.refreshAccountInfo());
  }

  @override
  void dispose() {
    if (_recordingHotkey) {
      widget.controller.windowService.cancelHotkeyRecording();
    }
    super.dispose();
  }

  ButtonStyle _linkStyle() => TextButton.styleFrom(
    foregroundColor: MacPalette.accent,
    padding: EdgeInsets.zero,
    minimumSize: const Size(0, 28),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: const TextStyle(fontSize: 12),
  );

  Future<void> _openDeliveryGuide() async {
    final url = 'https://drop.stacktao.cn/?lang=${AppLocale.locale.languageCode}#ai-install';
    try {
      if (await widget.controller.windowService.openExternalUrl(url)) return;
    } catch (_) {
      // Let users copy the address when their desktop cannot open a browser.
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.aiDeliveryGuide),
        content: SelectableText(url),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleRecordHotkey() async {
    if (_recordingHotkey) {
      await widget.controller.windowService.cancelHotkeyRecording();
      if (mounted) setState(() => _recordingHotkey = false);
      return;
    }
    setState(() {
      _recordingHotkey = true;
      _hotkeyHint = widget.controller.windowService.usesControlKey
          ? l10n.pressACombinationThatIncludesCtrl
          : l10n.pressAKeyCombinationItMust;
    });
    final res = await widget.controller.windowService.recordHotkeyNative();
    if (!mounted) return;
    final recorded = res['recorded'] as bool? ?? false;
    final ok = res['ok'] as bool? ?? true;
    final label = res['label'] as String? ?? widget.controller.windowService.hotkeyLabel;
    setState(() {
      _recordingHotkey = false;
      if (recorded) {
        _hotkeyHint = ok ? l10n.hotkeyActive(label) : l10n.hotkeyTakenChooseAnother(label);
      } else {
        _hotkeyHint = null;
      }
    });
    if (recorded && ok) {
      widget.controller.setBanner(l10n.hotkeyUpdatedTo(label));
    }
  }

  Future<void> _applyHotkeyPreset(
    String label,
    int keyCode,
    List<String> modifiers,
  ) async {
    if (_recordingHotkey) {
      await widget.controller.windowService.cancelHotkeyRecording();
      if (mounted) setState(() => _recordingHotkey = false);
    }
    final ok = await widget.controller.windowService.setHotkeyPreset(
      keyCode: keyCode,
      modifiers: modifiers,
    );
    if (!mounted) return;
    setState(() {
      _hotkeyHint = ok ? l10n.hotkeyActive(label) : l10n.hotkeyTakenTryAnother(label);
    });
    if (ok) {
      widget.controller.setBanner(l10n.hotkeySetTo(label));
    }
  }

  Future<void> _loadDir() async {
    final dir = await widget.controller.getEffectiveDownloadDir();
    if (mounted) setState(() => _effectiveDir = dir);
  }

  Future<void> _pickDownloadDir() async {
    await widget.controller.windowService.setModalOpen(true);
    try {
      final chosen =
          await widget.controller.windowService.pickDirectoryNative();
      if (chosen != null && chosen.isNotEmpty) {
        await widget.controller.setCustomDownloadDir(chosen);
        await _loadDir();
      }
    } finally {
      await widget.controller.windowService.setModalOpen(false);
    }
  }

  static List<(AppLanguage, String)> get _languages => [
        (AppLanguage.system, l10n.languageSystem),
        // Language names are shown in their own language.
        (AppLanguage.chinese, '简体中文'),
        (AppLanguage.english, 'English'),
      ];

  Future<void> _setLanguage(AppLanguage language) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppLocale.prefsKey, language.id);
    } catch (_) {}
    AppLocale.apply(language);
    if (mounted) setState(() {});
  }

  static List<(String, String)> get _policies => [
    ('smart', l10n.smart),
    ('p2p_only', l10n.p2pOnly),
    ('cloud_cached', l10n.saveToCloudShort),
  ];
  static List<(int, String)> get _ttls => [
    (0, l10n.serverDefault),
    (24, l10n.n24Hours),
    (168, l10n.n7Days),
    (720, l10n.n30Days),
  ];
  static const _thresholds = [
    (10, '10 MB'),
    (20, '20 MB'),
    (50, '50 MB'),
    (100, '100 MB'),
  ];

  /// Keep the server default available and limit explicit presets to the cap.
  static List<(int, String)> _ttlOptions(int? cap) {
    if (cap == null || cap <= 0) return _ttls;
    final options = _ttls.where((o) => o.$1 <= cap).toList();
    if (!options.any((o) => o.$1 == cap)) {
      options.add((cap, l10n.valueAtCap(cap % 24 == 0 ? l10n.daysCount(cap ~/ 24) : l10n.hoursCount(cap))));
    }
    return options;
  }

  /// The stored preference, shown as the cap when it exceeds it.
  static int _ttlValue(List<(int, String)> options, int value, int? cap) =>
      options.any((o) => o.$1 == value) ? value : (cap ?? value);

  static String _label<T>(List<(T, String)> options, T value) =>
      options.where((o) => o.$1 == value).firstOrNull?.$2 ?? '$value';

  Future<void> _choose<T>(
    String title,
    List<(T, String)> options,
    T selected,
    ValueChanged<T> onChanged, {
    String? footer,
  }) async {
    final value = await showPhoneChoice<T>(
      context,
      title: title,
      options: options,
      selected: selected,
      footer: footer,
      previousTitle: l10n.preferences,
    );
    if (value != null && value != selected) onChanged(value);
  }

  Future<void> _runWithModalGuard(Future<void> Function() action) async {
    await widget.controller.windowService.setModalOpen(true);
    try {
      await action();
    } finally {
      await widget.controller.windowService.setModalOpen(false);
    }
  }

  Future<void> _openChangePasswordDialog() async {
    final c = widget.controller;
    final hasPassword = c.accountInfo?.hasPassword ?? true;
    await _runWithModalGuard(() async {
      final changed = await showDialog<bool>(
        context: context,
        builder: (ctx) => _ChangePasswordDialog(
          controller: c,
          hasPassword: hasPassword,
        ),
      );
      if (changed == true && mounted) {
        c.setBanner(hasPassword ? l10n.passwordUpdated : l10n.passwordSetSuccess);
      }
    });
  }

  Future<void> _openBindEmailDialog() async {
    final c = widget.controller;
    final initialEmail = c.accountInfo?.email ?? c.user?.email ?? '';
    await _runWithModalGuard(() async {
      final bound = await showDialog<bool>(
        context: context,
        builder: (ctx) => _BindEmailDialog(
          controller: c,
          initialEmail: initialEmail,
        ),
      );
      if (bound == true && mounted) {
        c.setBanner(l10n.emailBoundSuccess);
      }
    });
  }

  Future<void> _openDeleteAccountDialog() async {
    final c = widget.controller;
    final info = c.accountInfo;
    final username = info?.username ?? c.user?.username ?? '';
    final hasPassword = info?.hasPassword ?? true;
    await _runWithModalGuard(() async {
      final deleted = await showDialog<bool>(
        context: context,
        builder: (ctx) => _DeleteAccountDialog(
          controller: c,
          username: username,
          hasPassword: hasPassword,
        ),
      );
      if (deleted == true && mounted) {
        Navigator.of(context).popUntil((r) => r.isFirst);
      }
    });
  }

  Future<void> _editP2pRelay() async {
    final c = widget.controller;
    final form = GlobalKey<FormState>();
    var value = c.customP2pRelayUrl ?? '';
    await _runWithModalGuard(() async {
      final result = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.p2pRelaySetting),
          content: Form(
            key: form,
            child: TextFormField(
              initialValue: value,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                hintText: 'https://relay.example.com',
                helperText: l10n.p2pRelayRestartHint,
                helperMaxLines: 3,
                errorMaxLines: 3,
              ),
              onChanged: (text) => value = text,
              validator: (text) => (text?.trim().isNotEmpty ?? false) &&
                      DropDrawerController.validatedP2pRelayUrl(text) == null
                  ? l10n.p2pRelayInvalidUrl
                  : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: () {
                if (form.currentState?.validate() ?? false) {
                  Navigator.of(context).pop(value);
                }
              },
              child: Text(l10n.save),
            ),
          ],
        ),
      );
      if (result != null && mounted) {
        try {
          await c.setCustomP2pRelayUrl(result);
        } catch (error) {
          c.setBanner(l10n.saveFailedColon(error));
        }
        if (mounted) setState(() {});
      }
    });
  }

  /// Phones: iOS Settings / Material 3 settings rows; each choice opens its
  /// own list, and explanations sit under the groups.
  Widget _buildPhoneBody(DropDrawerController c) {
    final thresholdMb = c.autoCloudThresholdBytes ~/ (1024 * 1024);
    final threshold = [10, 20, 50, 100].contains(thresholdMb) ? thresholdMb : 20;
    final policyFooter =
        l10n.smartSendsSmallFilesToThe;
    final isIosDefaultDir = c.windowService.isIOS && c.customDownloadDir == null;
    final info = c.accountInfo;
    final username = info?.username ?? c.user?.username;
    final email = info?.email ?? c.user?.email;
    final hasEmail = email != null && email.isNotEmpty;
    final hasPassword = info?.hasPassword ?? true;
    final emailBindingAvailable = info?.emailBindingAvailable ?? false;
    final googleLinked = info?.googleLinked ?? false;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        if (username != null)
          PhoneSection(
            header: l10n.accountSecurity,
            footer: l10n.accountSectionFooter,
            children: [
              PhoneRow(
                title: l10n.currentAccount,
                value: username,
                subtitle: googleLinked ? l10n.googleAccountLinked : null,
                chevron: false,
              ),
              PhoneRow(
                title: hasEmail && emailBindingAvailable
                    ? l10n.changeEmail
                    : (emailBindingAvailable ? l10n.bindEmail : l10n.boundEmail),
                value: hasEmail ? email : l10n.emailNotBound,
                subtitle: hasEmail && (info?.emailVerified ?? false)
                    ? l10n.emailVerifiedTag
                    : (emailBindingAvailable ? l10n.bindEmailSubtitle : null),
                chevron: emailBindingAvailable,
                onTap: emailBindingAvailable ? _openBindEmailDialog : null,
              ),
              if (c.billing != null && widget.onOpenBilling != null)
                PhoneRow(
                  title: l10n.billingTitle,
                  value: c.billing?.planName ?? l10n.billingNoPlan,
                  onTap: widget.onOpenBilling,
                ),
              if (c.e2ee.supported && widget.onOpenE2ee != null)
                PhoneRow(
                  title: l10n.e2eeTitle,
                  value: _e2eeLabel(),
                  onTap: widget.onOpenE2ee,
                ),
              PhoneRow(
                title: hasPassword ? l10n.changePassword : l10n.setPassword,
                subtitle: hasPassword
                    ? l10n.changePasswordSubtitle
                    : l10n.setPasswordSubtitle,
                onTap: _openChangePasswordDialog,
              ),
              PhoneRow(
                title: l10n.deleteAccount,
                subtitle: l10n.deleteAccountSubtitle,
                destructive: true,
                chevron: false,
                onTap: _openDeleteAccountDialog,
              ),
            ],
          ),
        PhoneSection(
          header: l10n.general,
          footer: l10n.languageFooter,
          children: [
            PhoneRow(
              title: l10n.language,
              value: _label(_languages, AppLocale.preference),
              onTap: () => _choose(
                l10n.language,
                _languages,
                AppLocale.preference,
                _setLanguage,
                footer: l10n.languageFooter,
              ),
            ),
          ],
        ),
        PhoneSection(
          header: l10n.transfer,
          footer: policyFooter,
          children: [
            PhoneRow(
              title: l10n.transferPolicyForNewFiles,
              value: _label(_policies, c.defaultDropPolicy),
              onTap: () => _choose(
                l10n.transferPolicy,
                _policies,
                c.defaultDropPolicy,
                c.setDropPolicy,
                footer: policyFooter,
              ),
            ),
            PhoneRow(
              title: l10n.smartModeCloudThreshold,
              value: _label(_thresholds, threshold),
              onTap: () => _choose(
                l10n.cloudThreshold,
                _thresholds,
                threshold,
                c.setAutoCloudThresholdMb,
                footer: l10n.inSmartModeFilesSmallerThan,
              ),
            ),
          ],
        ),
        PhoneSection(
          header: l10n.autoCleanup,
          footer: l10n.expiredItemsAreRemovedFromThe,
          children: [
            PhoneRow(
              title: l10n.defaultExpiration,
              value: _label(
                _ttlOptions(c.maxItemTtlHours),
                _ttlValue(_ttlOptions(c.maxItemTtlHours), c.defaultTtlHours, c.maxItemTtlHours),
              ),
              onTap: () => _choose(
                l10n.expiration,
                _ttlOptions(c.maxItemTtlHours),
                _ttlValue(_ttlOptions(c.maxItemTtlHours), c.defaultTtlHours, c.maxItemTtlHours),
                c.setDefaultTtlHours,
              ),
            ),
          ],
        ),
        PhoneSection(
          header: l10n.downloads,
          children: [
            if (isIosDefaultDir)
              PhoneRow(
                title: l10n.saveLocation,
                value: l10n.filesDropdrawer,
              )
            else
              PhoneRow(
                title: l10n.saveLocation,
                subtitle: _effectiveDir.isEmpty ? l10n.loading : _effectiveDir,
              ),
            if (c.customDownloadDir != null)
              PhoneRow(
                title: l10n.restoreDefaultLocation,
                action: true,
                onTap: () async {
                  await c.setCustomDownloadDir(null);
                  await _loadDir();
                },
              ),
          ],
        ),
        PhoneSection(
          children: [
            PhoneRow(
              title: l10n.p2pRelaySetting,
              subtitle: c.preferredP2pRelayUrl ?? l10n.p2pRelayAutomatic,
              onTap: _editP2pRelay,
            ),
          ],
        ),
        UpdateSettings(updates: c.updates, mobile: true),
        PhoneSection(
          footer: l10n.exportDiagnosticsSubtitle,
          children: [
            if (c.clientConfig?.sentryDsn != null || c.anonymousCrashes)
              PhoneRow(
                title: l10n.anonymousCrashes,
                trailing: AdaptiveSwitch(value: c.anonymousCrashes, onChanged: c.setAnonymousCrashes),
                chevron: false,
              ),
            PhoneRow(
              title: l10n.exportDiagnostics,
              action: true,
              onTap: c.exportDiagnostics,
            ),
          ],
        ),
      ],
    );
  }

  String _e2eeLabel() => switch (widget.controller.e2ee.status) {
    E2eeStatus.ready => l10n.e2eeOn,
    E2eeStatus.locked => l10n.e2eeLocked,
    _ => l10n.e2eeOff,
  };

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    final c = widget.controller;
    final isLinux = c.windowService.isLinux;
    // Linux shares the Windows shortcuts, presets and taskbar wording.
    final isWindows = c.windowService.isWindowsLike;
    final thresholdMb = c.autoCloudThresholdBytes ~/ (1024 * 1024);
    if (UiDensity.isTouch(context)) {
      return PhonePage(title: l10n.preferences, body: _buildPhoneBody(c));
    }
    final info = c.accountInfo;
    final username = info?.username ?? c.user?.username;
    final email = info?.email ?? c.user?.email;
    final hasEmail = email != null && email.isNotEmpty;
    final hasPassword = info?.hasPassword ?? true;
    final emailBindingAvailable = info?.emailBindingAvailable ?? false;
    final googleLinked = info?.googleLinked ?? false;

    return AdaptivePage(
      title: l10n.preferences,
      desktopHeader: Padding(
          padding: c.windowService.needsMacTrafficLightPadding
              ? const EdgeInsets.fromLTRB(78, 1, 10, 3)
              : const EdgeInsets.fromLTRB(10, 10, 12, 9),
          child: SizedBox(
            height: UiDensity.headerHeight(context),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                MacIconButton(
                  icon: CupertinoIcons.chevron_left,
                  tooltip: l10n.backToDrawer,
                  size: 15,
                  onPressed: widget.onBack,
                ),
                const SizedBox(width: 4),
                Text(
                  l10n.preferences,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
        ),
      body: ListView(
            padding: const EdgeInsets.all(14),
            children: [
              _SectionLabel(l10n.general),
              const SizedBox(height: 6),
              _GroupBox(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.language,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: MacPalette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          l10n.languageFooter,
                          style: _settingDescription,
                        ),
                        const SizedBox(height: 8),
                        MacSegmentedControl<AppLanguage>(
                          selected: AppLocale.preference,
                          items: _languages,
                          onChanged: _setLanguage,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _SectionLabel(l10n.transfersAutoCleanup),
              const SizedBox(height: 6),
              _GroupBox(
                children: [
                  _AccountActionRow(
                    title: l10n.p2pRelaySetting,
                    subtitle: c.preferredP2pRelayUrl ?? l10n.p2pRelayAutomatic,
                    buttonLabel: l10n.edit,
                    onPressed: _editP2pRelay,
                  ),
                  const GroupDivider(),
                  // Phones have no drop header, so the policy is chosen here.
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.transferPolicyForNewFiles,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: MacPalette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          l10n.smartSmallFilesAlsoGoTo,
                          style: _settingDescription,
                        ),
                        const SizedBox(height: 8),
                        MacSegmentedControl<String>(
                          selected: c.defaultDropPolicy,
                          items: [
                            ('smart', l10n.smart),
                            ('p2p_only', l10n.p2pOnly),
                            ('cloud_cached', l10n.saveToCloudShort),
                          ],
                          onChanged: c.setDropPolicy,
                        ),
                      ],
                    ),
                  ),
                  const GroupDivider(),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.defaultExpirationCleanup,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: MacPalette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          l10n.newFilesAndTextAreRemoved,
                          style: _settingDescription,
                        ),
                        const SizedBox(height: 8),
                        MacSegmentedControl<int>(
                          selected: _ttlValue(
                            _ttlOptions(c.maxItemTtlHours),
                            c.defaultTtlHours,
                            c.maxItemTtlHours,
                          ),
                          items: _ttlOptions(c.maxItemTtlHours),
                          onChanged: c.setDefaultTtlHours,
                        ),
                      ],
                    ),
                  ),
                  const GroupDivider(),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.smartModeAutoUploadThreshold,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: MacPalette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          l10n.filesSmallerThanThisAreCached,
                          style: _settingDescription,
                        ),
                        const SizedBox(height: 8),
                        MacSegmentedControl<int>(
                          selected: [10, 20, 50, 100].contains(thresholdMb)
                              ? thresholdMb
                              : 20,
                          items: const [
                            (10, '10 MB'),
                            (20, '20 MB'),
                            (50, '50 MB'),
                            (100, '100 MB'),
                          ],
                          onChanged: c.setAutoCloudThresholdMb,
                        ),
                      ],
                    ),
                  ),
                  const GroupDivider(),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              l10n.defaultDownloadFolder,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: MacPalette.textPrimary,
                              ),
                            ),
                            const Spacer(),
                            if (c.customDownloadDir != null)
                              GestureDetector(
                                onTap: () async {
                                  await c.setCustomDownloadDir(null);
                                  await _loadDir();
                                },
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: Text(
                                    l10n.restoreDefault,
                                    style: TextStyle(
                                      fontSize: DrawerStyle.caption,
                                      color: MacPalette.accent,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _effectiveDir.isEmpty ? l10n.loadingDots : _effectiveDir,
                          style: TextStyle(
                            fontSize: DrawerStyle.caption,
                            fontFamily: appMonospaceFont,
                            color: MacPalette.textSecondary,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            if (c.windowService.supportsEdgeDrawer)
                              Expanded(
                                child: SizedBox(
                                  height: 28,
                                  child: OutlinedButton(
                                    onPressed: _pickDownloadDir,
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: MacPalette.textPrimary,
                                      side: BorderSide(
                                        color: MacPalette.strongHairline,
                                        width: DrawerStyle.stroke(context),
                                      ),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: DrawerStyle.controlRadius,
                                      ),
                                    ),
                                    child: Text(
                                      l10n.changeFolder,
                                      style: TextStyle(fontSize: DrawerStyle.secondary),
                                    ),
                                  ),
                                ),
                              ),
                            if (c.windowService.supportsEdgeDrawer &&
                                _effectiveDir.isNotEmpty) ...[
                              const SizedBox(width: 8),
                              SizedBox(
                                height: 28,
                                child: OutlinedButton(
                                  onPressed: () => c.windowService
                                      .openDirectoryNative(_effectiveDir),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: MacPalette.textSecondary,
                                    side: BorderSide(
                                      color: MacPalette.hairline,
                                      width: DrawerStyle.stroke(context),
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: DrawerStyle.controlRadius,
                                    ),
                                  ),
                                  child: Text(
                                    l10n.open,
                                    style: TextStyle(fontSize: DrawerStyle.secondary),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (c.windowService.supportsEdgeDrawer) ...[
                const SizedBox(height: 16),
                _SectionLabel(isLinux
                    ? l10n.windowLinuxIntegration
                    : isWindows
                        ? l10n.windowWindowsIntegration
                        : l10n.windowMacosIntegration),
                const SizedBox(height: 6),
                _GroupBox(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.drawerEdge,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: MacPalette.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            l10n.youCanAlsoDragTheEdge,
                            style: _settingDescription,
                          ),
                          const SizedBox(height: 8),
                          MacSegmentedControl<String>(
                            selected: c.windowService.dockSide,
                            items: [
                              ('left', l10n.leftSideOfTheScreen),
                              ('right', l10n.rightSideOfTheScreen),
                            ],
                            onChanged: (side) =>
                                c.windowService.setDockSide(side),
                          ),
                        ],
                      ),
                    ),
                    const GroupDivider(),
                    _SwitchRow(
                      title: l10n.hideInFullscreen,
                      subtitle: l10n.hideInFullscreenHint,
                      value: c.windowService.hideInFullscreen,
                      onChanged: (v) => c.windowService.setHideInFullscreen(v),
                    ),
                    const GroupDivider(),
                    _SwitchRow(
                      title: l10n.globalShortcutToOpenTheDrawer,
                      subtitle: l10n.opensOrClosesTheDrawerFrom,
                      value: c.windowService.hotkeyEnabled,
                      onChanged: (v) async {
                        if (_recordingHotkey) {
                          await c.windowService.cancelHotkeyRecording();
                          if (mounted) setState(() => _recordingHotkey = false);
                        }
                        await c.windowService.setHotkeyEnabled(v);
                      },
                    ),
                    if (c.windowService.hotkeyEnabled)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    l10n.currentShortcut,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: DrawerStyle.caption,
                                      color: MacPalette.textSecondary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  flex: 2,
                                  child: GestureDetector(
                                    onTap: _toggleRecordHotkey,
                                    child: MouseRegion(
                                      cursor: SystemMouseCursors.click,
                                      child: AnimatedContainer(
                                        duration:
                                            const Duration(milliseconds: 140),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: _recordingHotkey
                                              ? MacPalette.accent
                                                  .withValues(alpha: 0.22)
                                              : MacPalette.fill(0.09),
                                          borderRadius:
                                              DrawerStyle.controlRadius,
                                          border: Border.all(
                                            color: _recordingHotkey
                                                ? MacPalette.accent
                                                : MacPalette.strongHairline,
                                            width:
                                                _recordingHotkey ? 1.0 : 0.7,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              // ⌘ is a Mac key; Windows shows a keyboard.
                                              _recordingHotkey || c.windowService.isWindowsLike
                                                  ? CupertinoIcons.keyboard
                                                  : CupertinoIcons.command,
                                              size: 12,
                                              color: _recordingHotkey
                                                  ? MacPalette.accent
                                                  : MacPalette.textSecondary,
                                            ),
                                            const SizedBox(width: 6),
                                            Flexible(
                                              child: Text(
                                                _recordingHotkey
                                                    ? l10n.pressAKeyCombination
                                                    : c.windowService
                                                        .hotkeyLabel,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: DrawerStyle.secondary,
                                                  fontWeight: FontWeight.w600,
                                                  fontFamily: appMonospaceFont,
                                                  color: _recordingHotkey
                                                      ? MacPalette.accent
                                                      : MacPalette.textPrimary,
                                                ),
                                              ),
                                            ),
                                            if (!_recordingHotkey) ...[
                                              const SizedBox(width: 6),
                                              Flexible(
                                                child: Text(
                                                  l10n.clickToChange,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 10,
                                                    color:
                                                        MacPalette.textTertiary,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            if (_hotkeyHint != null) ...[
                              const SizedBox(height: 6),
                              Text(
                                _hotkeyHint!,
                                style: TextStyle(
                                  fontSize: DrawerStyle.caption,
                                  color: _recordingHotkey
                                      ? MacPalette.accent
                                      : MacPalette.textSecondary,
                                ),
                              ),
                            ],
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final (label, key, modifiers) in isWindows
                                    ? const [
                                        ('Alt+Shift+D', 0x44, ['option', 'shift']),
                                        ('Ctrl+Alt+D', 0x44, ['control', 'option']),
                                        ('Ctrl+Shift+D', 0x44, ['control', 'shift']),
                                        ('Ctrl+Shift+X', 0x58, ['control', 'shift']),
                                      ]
                                    : const [
                                        ('⌥⇧D', 2, ['option', 'shift']),
                                        ('⌃⌥D', 2, ['control', 'option']),
                                        ('⌃⇧D', 2, ['control', 'shift']),
                                        ('⌘⇧X', 7, ['command', 'shift']),
                                      ])
                                  _hotkeyPresetChip(
                                    label: label,
                                    active: c.windowService.hotkeyLabel == label,
                                    onTap: () => _applyHotkeyPreset(label, key, modifiers),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Container(
                              padding: const EdgeInsets.all(9),
                              decoration: BoxDecoration(
                                color: c.windowService.hasGlobalHotkeyPermission
                                    ? MacPalette.green.withValues(alpha: 0.1)
                                    : MacPalette.amber.withValues(alpha: 0.1),
                                borderRadius: DrawerStyle.controlRadius,
                                border: Border.all(
                                  color: c.windowService.hasGlobalHotkeyPermission
                                      ? MacPalette.green.withValues(alpha: 0.3)
                                      : MacPalette.amber.withValues(alpha: 0.35),
                                  width: DrawerStyle.stroke(context),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: c.windowService
                                                  .hasGlobalHotkeyPermission
                                              ? MacPalette.green
                                              : MacPalette.amber,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          c.windowService
                                                  .hasGlobalHotkeyPermission
                                              ? l10n.hotkeyReady(c.windowService.hotkeyLabel)
                                              : c.windowService.hotkeyEngine == 'wayland'
                                                  ? l10n.waylandBlocksGlobalShortcuts
                                                  : isWindows
                                                  ? l10n.theGlobalShortcutMayAlreadyBe
                                                  : l10n.dropdrawerNeedsMacosAccessibilityPermissionTo,
                                          style: TextStyle(
                                            fontSize: DrawerStyle.caption,
                                            color: MacPalette.textPrimary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (!isWindows &&
                                      !c.windowService.hasGlobalHotkeyPermission) ...[
                                    const SizedBox(height: 8),
                                    Row(
                                      children: [
                                        SizedBox(
                                          height: 25,
                                          child: FilledButton(
                                            onPressed: () => c.windowService
                                                .requestAccessibilityPermission(),
                                            style: FilledButton.styleFrom(
                                              backgroundColor:
                                                  MacPalette.textPrimary,
                                              foregroundColor:
                                                  MacPalette.onTextPrimary,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 10,
                                              ),
                                              shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                            ),
                                            child: Text(
                                              l10n.openAccessibilitySettings,
                                              style: TextStyle(
                                                fontSize: DrawerStyle.caption,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        SizedBox(
                                          height: 25,
                                          child: OutlinedButton(
                                            onPressed: () async {
                                              await c.windowService
                                                  .refreshSystemSettings();
                                              if (c.windowService
                                                  .hasGlobalHotkeyPermission) {
                                                c.setBanner(l10n.permissionGrantedTheGlobalShortcutWorks);
                                              } else {
                                                c.setBanner(
                                                  l10n.permissionNotDetectedYetEnableDropdrawer,
                                                );
                                              }
                                            },
                                            style: OutlinedButton.styleFrom(
                                              foregroundColor:
                                                  MacPalette.textSecondary,
                                              side: BorderSide(
                                                color: MacPalette.hairline,
                                                width: DrawerStyle.stroke(context),
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 9,
                                              ),
                                              shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                            ),
                                            child: Text(
                                              l10n.checkAgain,
                                              style: TextStyle(fontSize: DrawerStyle.caption),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    const GroupDivider(),
                    _SwitchRow(
                      title: c.windowService.isWindows
                          ? l10n.showTaskbarInEdgeMode
                          : isWindows ? l10n.showTheDrawerInTheTaskbar : l10n.showDockInEdgeMode,
                      subtitle: c.windowService.isWindows
                          ? l10n.taskbarInEdgeModeHint
                          : isWindows ? l10n.whenOffOpenTheDrawerFrom : l10n.dockInEdgeModeHint,
                      value: c.windowService.showDockIcon,
                      onChanged: (v) => c.windowService.setShowDockIcon(v),
                    ),
                    if (c.windowService.isWindows) ...[
                      const GroupDivider(),
                      _SwitchRow(
                        title: l10n.translucentBackground,
                        subtitle: c.windowService.windowsBackdropEnabled &&
                                !c.windowService.windowsBackdrop
                            ? l10n.notSupportedOnThisSystemRequires
                            : l10n.usesTheWindows11MicaAcrylic,
                        value: c.windowService.windowsBackdropEnabled,
                        onChanged: (v) async {
                          await c.windowService.setWindowsBackdrop(v);
                          if (mounted) setState(() {});
                        },
                      ),
                    ],
                    const GroupDivider(),
                    _SwitchRow(
                      title: l10n.launchAtLogin,
                      subtitle: isLinux
                          ? l10n.startsWhenYouLogInToLinux
                          : isWindows
                              ? l10n.staysInTheSystemTrayWhen
                              : l10n.runsQuietlyInTheMenuBar,
                      value: c.windowService.launchAtLogin,
                      onChanged: (v) async {
                        final ok = await c.windowService.setLaunchAtLogin(v);
                        c.setBanner(
                          ok
                              ? (v ? l10n.launchAtLoginTurnedOn : l10n.launchAtLoginTurnedOff)
                              : l10n.couldnTChangeLaunchAtLogin,
                        );
                      },
                    ),
                  ],
                ),
              ] else if (c.windowService.isLinux) ...[
                // Linux runs as a normal window for now: no edge drawer,
                // global hotkey or tray yet, so only autostart applies.
                const SizedBox(height: 16),
                _SectionLabel(l10n.windowLinuxIntegration),
                const SizedBox(height: 6),
                _GroupBox(
                  children: [
                    _SwitchRow(
                      title: l10n.launchAtLogin,
                      subtitle: l10n.startsWhenYouLogInToLinux,
                      value: c.windowService.launchAtLogin,
                      onChanged: (v) async {
                        final ok = await c.windowService.setLaunchAtLogin(v);
                        c.setBanner(
                          ok
                              ? (v ? l10n.launchAtLoginTurnedOn : l10n.launchAtLoginTurnedOff)
                              : l10n.couldnTChangeLaunchAtLogin,
                        );
                      },
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              _GroupBox(children: [
                _SwitchRow(
                  title: l10n.clipboardSync,
                  subtitle: c.windowService.isMobile ? l10n.clipboardSyncPhoneHint : '${l10n.clipboardSyncHint} ${l10n.clipboardTargetsHint}',
                  value: c.clipboardSyncEnabled,
                  onChanged: c.setClipboardSync,
                ),
                if (!c.windowService.isMobile) ...[
                  const GroupDivider(),
                  _SwitchRow(
                    title: l10n.systemNotifications,
                    subtitle: l10n.systemNotificationsHint,
                    value: c.systemNotifications,
                    onChanged: c.setSystemNotifications,
                  ),
                ],
              ]),
              if (!c.windowService.isMobile) ...[
                const SizedBox(height: 16),
                _GroupBox(children: [
                  _SwitchRow(
                    title: l10n.aiDelivery,
                    subtitle: c.desktopDeliveryBusy ? l10n.aiDeliveryWorking
                        : _deliverySettingFailed ? l10n.aiDeliveryFailed
                        : c.desktopDeliveryEnabled ? c.deliveryReadyText : l10n.aiDeliveryHint,
                    help: Wrap(
                      spacing: 14,
                      children: [
                        TextButton.icon(
                          onPressed: _openDeliveryGuide,
                          style: _linkStyle(),
                          icon: const Icon(CupertinoIcons.arrow_up_right_square, size: 14),
                          label: Text(l10n.aiDeliveryGuide),
                        ),
                        TextButton.icon(
                          onPressed: () => unawaited(c.copyDeliveryMcpConfig()),
                          style: _linkStyle(),
                          icon: const Icon(CupertinoIcons.doc_on_clipboard, size: 14),
                          label: Text(l10n.aiDeliveryCopyMcp),
                        ),
                      ],
                    ),
                    value: c.desktopDeliveryEnabled,
                    onChanged: (enabled) async {
                      if (c.desktopDeliveryBusy) return;
                      await c.setDesktopDelivery(enabled);
                      if (mounted) setState(() => _deliverySettingFailed = c.desktopDeliveryEnabled != enabled);
                    },
                  ),
                ]),
              ],
              // Rarely needed, so last: account security, then version and updates.
              if (username != null) ...[
                const SizedBox(height: 16),
                _SectionLabel(l10n.accountSecurity),
                const SizedBox(height: 6),
                _GroupBox(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  username,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: DrawerStyle.body,
                                    fontWeight: FontWeight.w600,
                                    color: MacPalette.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  hasEmail
                                      ? (info?.emailVerified == true
                                          ? '$email · ${l10n.emailVerifiedTag}'
                                          : email)
                                      : l10n.emailNotBound,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: DrawerStyle.caption,
                                    color: MacPalette.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (googleLinked) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: MacPalette.fill(0.08),
                                borderRadius: BorderRadius.circular(5),
                                border: Border.all(
                                  color: MacPalette.hairline,
                                  width: DrawerStyle.stroke(context),
                                ),
                              ),
                              child: Text(
                                l10n.googleAccountLinked,
                                style: TextStyle(
                                  fontSize: 10,
                                  color: MacPalette.textSecondary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (c.billing != null && widget.onOpenBilling != null) ...[
                      const GroupDivider(),
                      _AccountActionRow(
                        title: l10n.billingTitle,
                        subtitle: c.billing?.planName ?? l10n.billingNoPlan,
                        buttonLabel: l10n.billingView,
                        onPressed: widget.onOpenBilling!,
                      ),
                    ],
                    if (c.e2ee.supported && widget.onOpenE2ee != null) ...[
                      const GroupDivider(),
                      _AccountActionRow(
                        title: l10n.e2eeTitle,
                        subtitle: _e2eeLabel(),
                        buttonLabel: l10n.billingView,
                        onPressed: widget.onOpenE2ee!,
                      ),
                    ],
                    const GroupDivider(),
                    _AccountActionRow(
                      title: hasPassword
                          ? l10n.changePassword
                          : l10n.setPassword,
                      subtitle: hasPassword
                          ? l10n.changePasswordSubtitle
                          : l10n.setPasswordSubtitle,
                      buttonLabel: hasPassword
                          ? l10n.changePassword
                          : l10n.setPassword,
                      onPressed: _openChangePasswordDialog,
                    ),
                    if (emailBindingAvailable) ...[
                      const GroupDivider(),
                      _AccountActionRow(
                        title: hasEmail ? l10n.changeEmail : l10n.bindEmail,
                        subtitle: l10n.bindEmailSubtitle,
                        buttonLabel:
                            hasEmail ? l10n.changeEmail : l10n.bindEmail,
                        onPressed: _openBindEmailDialog,
                      ),
                    ],
                    const GroupDivider(),
                    _AccountActionRow(
                      title: l10n.deleteAccount,
                      subtitle: l10n.deleteAccountSubtitle,
                      buttonLabel: l10n.deleteAccount,
                      destructive: true,
                      onPressed: _openDeleteAccountDialog,
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              _SectionLabel(l10n.aboutUpdates),
              const SizedBox(height: 6),
              _GroupBox(
                children: [
                  UpdateSettings(
                    updates: c.updates,
                    mobile: c.windowService.isMobile,
                  ),
                  const GroupDivider(),
                  if (c.clientConfig?.sentryDsn != null || c.anonymousCrashes) ...[
                    _SwitchRow(
                      title: l10n.anonymousCrashes,
                      subtitle: 'Sentry',
                      value: c.anonymousCrashes,
                      onChanged: c.setAnonymousCrashes,
                    ),
                    const GroupDivider(),
                  ],
                  _AccountActionRow(
                    title: l10n.exportDiagnostics,
                    subtitle: l10n.exportDiagnosticsSubtitle,
                    buttonLabel: l10n.exportDiagnostics,
                    onPressed: c.exportDiagnostics,
                  ),
                ],
              ),
            ],
          ),
    );
  }

  Widget _hotkeyPresetChip({
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: active
                ? MacPalette.fill(0.16)
                : MacPalette.fill(0.05),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: active ? MacPalette.strongHairline : MacPalette.hairline,
              width: DrawerStyle.stroke(context),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: DrawerStyle.caption,
              fontFamily: appMonospaceFont,
              color: active ? MacPalette.textPrimary : MacPalette.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;
  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: DrawerStyle.secondary,
        fontWeight: FontWeight.w500,
        color: MacPalette.textSecondary,
      ),
    );
  }
}

class _GroupBox extends StatelessWidget {
  final List<Widget> children;
  const _GroupBox({required this.children});

  @override
  Widget build(BuildContext context) {
    return GroupPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class _SwitchRow extends StatelessWidget {
  final String title;
  final String subtitle;
  final Widget? help;
  final bool value;
  final ValueChanged<bool> onChanged;

  const _SwitchRow({
    required this.title,
    required this.subtitle,
    this.help,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: MacPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: _settingDescription,
                ),
                ?help,
              ],
            ),
          ),
          const SizedBox(width: 8),
          AdaptiveSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _AccountActionRow extends StatelessWidget {
  final String title;
  final String subtitle;
  final String buttonLabel;
  final bool destructive;
  final VoidCallback onPressed;

  const _AccountActionRow({
    required this.title,
    required this.subtitle,
    required this.buttonLabel,
    this.destructive = false,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: destructive ? MacPalette.red : MacPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: _settingDescription,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            height: 26,
            child: OutlinedButton(
              onPressed: onPressed,
              style: OutlinedButton.styleFrom(
                foregroundColor:
                    destructive ? MacPalette.red : MacPalette.textPrimary,
                side: BorderSide(
                  color: destructive
                      ? MacPalette.red.withValues(alpha: 0.45)
                      : MacPalette.strongHairline,
                  width: DrawerStyle.stroke(context),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
              child: Text(
                buttonLabel,
                style: const TextStyle(fontSize: DrawerStyle.caption),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
