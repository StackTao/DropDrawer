import 'dart:async';

import 'package:flutter/material.dart';

import '../models/models.dart';
import '../state/drawer_controller.dart';
import 'phone_page.dart';
import 'oauth_confirmation.dart';
import 'pairing_dialogs.dart';
import 'theme.dart';
import '../l10n/l10n.dart';
import 'nearby_view.dart';

enum _AuthMode { login, register, resetPassword }

class LoginScreen extends StatefulWidget {
  final DropDrawerController controller;

  const LoginScreen({super.key, required this.controller});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  late final TextEditingController _serverCtrl;
  final _userCtrl = TextEditingController();
  final _emailCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  final _inviteCtrl = TextEditingController();
  final _passCtrl = TextEditingController();

  _AuthMode _mode = _AuthMode.login;
  AuthPublicConfig? _serverConfig;
  bool _checkingServer = true;
  int _configRequest = 0;
  Timer? _configDebounce;
  Timer? _cooldownTimer;
  int _codeCooldown = 0;
  bool _sendingCode = false;
  bool _loading = false;
  String? _googleCode;
  bool _waitingForGoogle = false;
  bool _cancelGoogle = false;
  String? _error;
  String? _info;

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.windowService.setLoginVisible(true));
    _serverCtrl = TextEditingController(text: widget.controller.serverUrl);
    // Most people use the default service; its address stays under Advanced.
    _showServer = _isCustomServer(widget.controller.serverUrl);
    _serverCtrl.addListener(_onServerUrlChanged);
    _serverLinkRevision = widget.controller.serverLinkRevision;
    widget.controller.addListener(_onControllerChanged);
    unawaited(_loadServerAuthConfig());
  }

  @override
  void dispose() {
    unawaited(widget.controller.windowService.setLoginVisible(false));
    widget.controller.removeListener(_onControllerChanged);
    _configDebounce?.cancel();
    _cooldownTimer?.cancel();
    _serverCtrl.removeListener(_onServerUrlChanged);
    _serverCtrl.dispose();
    _userCtrl.dispose();
    _emailCtrl.dispose();
    _codeCtrl.dispose();
    _inviteCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  bool _termsAccepted = false;
  bool _showServer = false;
  int _serverLinkRevision = 0;

  /// A scanned server QR code fills in the address.
  void _onControllerChanged() {
    final c = widget.controller;
    if (c.serverLinkRevision == _serverLinkRevision) return;
    _serverLinkRevision = c.serverLinkRevision;
    _serverCtrl.text = c.serverUrl;
    setState(() => _showServer = true);
  }

  static bool _isCustomServer(String url) {
    String trim(String u) => u.trim().replaceFirst(RegExp(r'/+$'), '');
    return trim(url).isNotEmpty &&
        trim(url) != trim(DropDrawerController.defaultServerUrl);
  }

  /// A group must not start with a divider once the server row is hidden.
  static List<Widget> _trimLeadingDivider(List<Widget> rows) =>
      rows.isNotEmpty && rows.first is GroupDivider ? rows.sublist(1) : rows;

  void _onServerUrlChanged() {
    _configRequest++;
    _passCtrl.clear();
    _codeCtrl.clear();
    _inviteCtrl.clear();
    _cooldownTimer?.cancel();
    setState(() {
      _checkingServer = true;
      _serverConfig = null;
      _termsAccepted = false;
      _cancelGoogle = true;
      _googleCode = null;
      _codeCooldown = 0;
      _error = null;
      _info = null;
    });
    _configDebounce?.cancel();
    _configDebounce = Timer(const Duration(milliseconds: 500), () {
      if (mounted) unawaited(_loadServerAuthConfig());
    });
  }

  Future<void> _loadServerAuthConfig() async {
    final request = ++_configRequest;
    if (!_checkingServer) setState(() => _checkingServer = true);
    final target = _serverCtrl.text.trim();
    final cfg = await widget.controller.fetchServerAuthConfig(target);
    if (!mounted || request != _configRequest || _serverCtrl.text.trim() != target) return;
    setState(() {
      _checkingServer = false;
      _serverConfig = cfg;
      if (cfg != null) {
        if (!cfg.registrationAllowed && _mode == _AuthMode.register) {
          _mode = _AuthMode.login;
        }
        if (!cfg.emailPasswordResetEnabled &&
            _mode == _AuthMode.resetPassword) {
          _mode = _AuthMode.login;
        }
      }
    });
  }

  void _startCooldown() {
    _cooldownTimer?.cancel();
    setState(() => _codeCooldown = 60);
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_codeCooldown <= 1) {
        timer.cancel();
        setState(() => _codeCooldown = 0);
      } else {
        setState(() => _codeCooldown -= 1);
      }
    });
  }

  Future<void> _sendCode() async {
    if (_sendingCode || _codeCooldown > 0) return;
    final email = _emailCtrl.text.trim();
    if (email.isEmpty || !email.contains('@')) {
      setState(() {
        _error = l10n.enterAValidEmailAddressFirst;
        _info = null;
      });
      return;
    }
    setState(() {
      _sendingCode = true;
      _error = null;
      _info = null;
    });
    try {
      await widget.controller.sendEmailVerificationCode(
        url: _serverCtrl.text,
        email: email,
        purpose: _mode == _AuthMode.resetPassword
            ? 'reset_password'
            : 'register',
      );
      if (mounted) {
        _startCooldown();
        setState(() => _info = l10n.verificationCodeSentCheckYourEmail);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = describeError(e));
      }
    } finally {
      if (mounted) setState(() => _sendingCode = false);
    }
  }

  /// Terms the user must accept in the current mode, if any.
  TermsInfo? get _requiredTerms =>
      _mode == _AuthMode.register ? _serverConfig?.terms : null;

  /// The accepted version to send, or `false` after showing why it can't go on.
  (bool, String?) _termsConsent() {
    final terms = _requiredTerms;
    if (terms == null) return (true, null);
    if (_termsAccepted) return (true, terms.version);
    setState(() {
      _error = l10n.acceptTermsFirst;
      _info = null;
    });
    return (false, null);
  }

  Future<void> _openTerms(TermsInfo terms) async {
    if (!await widget.controller.windowService.openExternalUrl(
          terms.resolve(_serverCtrl.text),
        ) &&
        mounted) {
      setState(() => _error = l10n.enterAValidServerAddressFirst);
    }
  }

  Future<void> _submit() async {
    if (_loading) return;
    final (consented, acceptedTerms) = _termsConsent();
    if (!consented) return;
    setState(() {
      _loading = true;
      _error = null;
      _info = null;
    });
    try {
      if (_mode == _AuthMode.resetPassword) {
        await widget.controller.resetPasswordWithEmail(
          url: _serverCtrl.text,
          email: _emailCtrl.text.trim(),
          code: _codeCtrl.text.trim(),
          newPassword: _passCtrl.text,
        );
        if (mounted) {
          setState(() {
            _mode = _AuthMode.login;
            _userCtrl.text = _emailCtrl.text.trim();
            _codeCtrl.clear();
            _passCtrl.clear();
            _info = l10n.passwordResetSignInWithYour;
          });
        }
        return;
      }

      await widget.controller.authenticate(
        url: _serverCtrl.text,
        username: _userCtrl.text.trim(),
        password: _passCtrl.text,
        isRegister: _mode == _AuthMode.register,
        email: _mode == _AuthMode.register ? _emailCtrl.text.trim() : null,
        emailCode: _mode == _AuthMode.register ? _codeCtrl.text.trim() : null,
        inviteCode: _mode == _AuthMode.register
            ? _inviteCtrl.text.trim()
            : null,
        acceptedTermsVersion: acceptedTerms,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _error = describeError(e));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _signInWithPairing() async {
    if (_loading) return;
    if (_serverCtrl.text.trim().isEmpty) {
      setState(() => _error = l10n.pairEnterServerFirst);
      return;
    }
    setState(() {
      _error = null;
      _info = null;
    });
    await showPairingSignInDialog(context, widget.controller, _serverCtrl.text);
  }

  Future<void> _signInWithGoogle() async {
    if (_loading) return;
    final inviteCode = _mode == _AuthMode.register
        ? _inviteCtrl.text.trim()
        : null;
    if (_mode == _AuthMode.register &&
        (_serverConfig?.inviteCodeRequired ?? false) &&
        (inviteCode == null || inviteCode.isEmpty)) {
      setState(() {
        _error = l10n.thisServerRequiresAnInvitationCode;
        _info = null;
      });
      return;
    }
    final (consented, acceptedTerms) = _termsConsent();
    if (!consented) return;
    setState(() {
      _loading = true;
      _cancelGoogle = false;
      _error = null;
      _info = null;
    });
    try {
      await widget.controller.authenticateWithGoogle(
        url: _serverCtrl.text,
        inviteCode: inviteCode,
        acceptedTermsVersion: acceptedTerms,
        isCancelled: () => !mounted || _cancelGoogle,
        canPoll: () {
          final window = widget.controller.windowService;
          return !(window.isAndroid || window.isIOS) ||
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.resumed;
        },
        confirmDevice: (code) {
          _googleCode = code;
          return showOAuthConfirmation(context, code);
        },
        onBrowserOpened: () => setState(() => _waitingForGoogle = true),
      );
    } catch (e) {
      if (mounted && !_cancelGoogle) {
        setState(() => _error = describeError(e));
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _googleCode = null;
          _waitingForGoogle = false;
        });
      }
    }
  }

  Future<void> _openPrivacyNotice() async {
    final base = _serverCtrl.text.trim().replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse('$base/privacy');
    if (uri != null &&
        (uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host.isNotEmpty &&
        await widget.controller.windowService.openExternalUrl(uri.toString())) {
      return;
    }
    if (mounted) setState(() => _error = l10n.enterAValidServerAddressFirst);
  }

  @override
  Widget build(BuildContext context) {
    final isMobile = widget.controller.windowService.isMobile;
    // Keep secondary actions on the phone caption step while honoring system scaling.
    final hintSize = isMobile ? DrawerStyle.caption : DrawerStyle.secondary;
    final cfg = _serverConfig;
    final showPasswordForm =
        _mode != _AuthMode.login || (cfg?.passwordLoginEnabled ?? true);
    final showRegisterToggle = cfg?.registrationAllowed ?? true;
    final requireEmail =
        _mode == _AuthMode.register &&
        (cfg?.emailVerificationRequired ?? false);
    final requireInvite =
        _mode == _AuthMode.register && (cfg?.inviteCodeRequired ?? false);
    final showResetEntry =
        _mode == _AuthMode.login && (cfg?.emailPasswordResetEnabled ?? false);
    final showGoogleBtn = cfg == null || cfg.googleEnabled;

    final submitLabel = switch (_mode) {
      _AuthMode.login => l10n.continueLabel,
      _AuthMode.register => l10n.createAccountAndConnect,
      _AuthMode.resetPassword => l10n.resetPassword,
    };

    final screen = Scaffold(
      backgroundColor: isMobile ? MacPalette.background : Colors.transparent,
      body: Container(
        decoration: BoxDecoration(
          color: isMobile ? MacPalette.background : MacPalette.surfaceTint,
          border: isMobile
              ? null
              : Border.all(
                  color: MacPalette.hairline,
                  width: DrawerStyle.stroke(context),
                ),
        ),
        child: SafeArea(
          top: isMobile,
          bottom: isMobile,
          child: Center(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                isMobile ? 24 : 32,
                isMobile ? 28 : 44,
                isMobile ? 24 : 32,
                28,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: isMobile ? 360 : 300),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Image.asset(
                        'assets/dropdrawer-icon.png',
                        width: isMobile ? 76 : 60,
                        height: isMobile ? 76 : 60,
                        excludeFromSemantics: true,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'DropDrawer',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: isMobile ? 25 : 19,
                        fontWeight: isMobile
                            ? FontWeight.w700
                            : FontWeight.w600,
                        letterSpacing: -0.3,
                        color: MacPalette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _mode == _AuthMode.resetPassword
                          ? l10n.resetYourPasswordWithAnEmail
                          : l10n.aDrawerForFilesAcrossYour,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: MacPalette.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 24),
                    // Grouped form
                    GroupPanel(
                      child: Column(
                        children: _trimLeadingDivider([
                          if (_showServer)
                            MacFormField(
                              controller: _serverCtrl,
                              label: l10n.server,
                              placeholder:
                                  DropDrawerController.defaultServerUrl,
                            ),
                          if (showPasswordForm &&
                              _mode != _AuthMode.resetPassword) ...[
                            const GroupDivider(),
                            MacFormField(
                              controller: _userCtrl,
                              label: l10n.account,
                              placeholder: _mode == _AuthMode.login
                                  ? l10n.usernameOrVerifiedEmail
                                  : l10n.enterYourUsername,
                            ),
                          ],
                          if (requireEmail ||
                              _mode == _AuthMode.resetPassword) ...[
                            const GroupDivider(),
                            MacFormField(
                              controller: _emailCtrl,
                              label: l10n.email,
                              placeholder: 'you@example.com',
                            ),
                            const GroupDivider(),
                            Row(
                              children: [
                                Expanded(
                                  child: MacFormField(
                                    controller: _codeCtrl,
                                    label: l10n.verificationCode,
                                    placeholder: l10n.n6Digits,
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(right: 8),
                                  child: TextButton(
                                    onPressed:
                                        (_sendingCode ||
                                            _codeCooldown > 0 ||
                                            _loading)
                                        ? null
                                        : _sendCode,
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      minimumSize: Size.zero,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    child: Text(
                                      _sendingCode
                                          ? l10n.sending
                                          : (_codeCooldown > 0
                                                ? '${_codeCooldown}s'
                                                : l10n.sendCode),
                                      style: TextStyle(
                                        fontSize: hintSize,
                                        color: _codeCooldown > 0
                                            ? MacPalette.textTertiary
                                            : MacPalette.accent,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                          if (requireInvite) ...[
                            const GroupDivider(),
                            MacFormField(
                              controller: _inviteCtrl,
                              label: l10n.invitationCode,
                              placeholder: l10n.enterTheInvitationCodeFromYour,
                            ),
                          ],
                          if (showPasswordForm) ...[
                            const GroupDivider(),
                            MacFormField(
                              controller: _passCtrl,
                              label: _mode == _AuthMode.resetPassword
                                  ? l10n.newPassword
                                  : l10n.password,
                              placeholder: l10n.atLeast6Characters,
                              obscureText: true,
                              onSubmitted: (_) => _submit(),
                            ),
                          ],
                        ]),
                      ),
                    ),
                    Text(l10n.serverGuide,
                        style: TextStyle(fontSize: hintSize, color: MacPalette.textSecondary)),
                    if (_showServer) ...[
                      const SizedBox(height: 8),
                      Text(_checkingServer ? l10n.serverChecking :
                          _serverConfig == null ? l10n.serverUnreachable : l10n.serverReached,
                        style: TextStyle(fontSize: hintSize, color: MacPalette.textPrimary)),
                      Wrap(children: [
                        if (!_checkingServer && _serverConfig == null)
                          TextButton(onPressed: _loadServerAuthConfig, child: Text(l10n.serverRetry)),
                        TextButton(onPressed: () {
                          _serverCtrl.text = DropDrawerController.defaultServerUrl;
                          setState(() => _showServer = false);
                        }, child: Text(l10n.serverReset)),
                      ]),
                    ] else
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: () => setState(() => _showServer = true),
                          child: Text(
                            l10n.useYourOwnServer,
                            style: TextStyle(
                              fontSize: hintSize,
                              color: MacPalette.textSecondary,
                            ),
                          ),
                        ),
                      ),
                    if (Uri.tryParse(_serverCtrl.text.trim())?.scheme == 'http')
                      Text(
                        l10n.httpLoginWarning,
                        style: TextStyle(color: MacPalette.amber),
                      ),
                    if (_info != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        _info!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: MacPalette.green,
                          fontSize: hintSize,
                        ),
                      ),
                    ],
                    if (_requiredTerms case final terms?) ...[
                      const SizedBox(height: 10),
                      _TermsConsent(
                        accepted: _termsAccepted,
                        fontSize: hintSize,
                        onChanged: _loading
                            ? null
                            : (v) => setState(() => _termsAccepted = v),
                        onOpen: () => _openTerms(terms),
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: MacPalette.red,
                          fontSize: hintSize,
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    if (showPasswordForm)
                      SizedBox(
                        height: isMobile ? 50 : 36,
                        child: ElevatedButton(
                          onPressed: _loading ? null : _submit,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: isMobile
                                ? MacPalette.accent
                                : MacPalette.textPrimary,
                            foregroundColor: isMobile
                                ? MacPalette.onAccent
                                : MacPalette.onTextPrimary,
                            disabledBackgroundColor: MacPalette.fill(0.25),
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                isMobile ? 12 : 9,
                              ),
                            ),
                            textStyle: Theme.of(context).textTheme.labelLarge
                                ?.copyWith(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          child: _loading
                              ? SizedBox(
                                  width: 15,
                                  height: 15,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.8,
                                    color: isMobile
                                        ? MacPalette.onAccent
                                        : MacPalette.onTextPrimary,
                                  ),
                                )
                              : Text(submitLabel),
                        ),
                      ),
                    if (showGoogleBtn && _mode != _AuthMode.resetPassword) ...[
                      if (showPasswordForm) const SizedBox(height: 8),
                      if (_waitingForGoogle) ...[
                        Text(
                          l10n.finishGoogleAuthorizationInYourBrowser,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: MacPalette.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                        if (_googleCode case final code?) DeviceCode(code),
                        TextButton(
                          onPressed: _cancelGoogle
                              ? null
                              : () => setState(() => _cancelGoogle = true),
                          child: Text(l10n.stopWaiting),
                        ),
                      ] else
                        SizedBox(
                          height: isMobile ? 50 : 36,
                          child: OutlinedButton(
                            style: isMobile
                                ? OutlinedButton.styleFrom(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                  )
                                : null,
                            onPressed: _loading ? null : _signInWithGoogle,
                            child: Text(
                              _mode == _AuthMode.register
                                  ? l10n.signUpWithGoogle
                                  : l10n.signInWithGoogle,
                            ),
                          ),
                        ),
                    ],
                    if (!_loading)
                      Wrap(
                        alignment: WrapAlignment.center,
                        children: [
                          if (_mode == _AuthMode.login)
                            TextButton(
                              onPressed: () => openNearbyPage(context, widget.controller),
                              child: Text(
                                l10n.nearbyNoAccount,
                                style: TextStyle(color: MacPalette.accent, fontSize: hintSize),
                              ),
                            ),
                          if (_mode == _AuthMode.login)
                            TextButton(
                              onPressed: _signInWithPairing,
                              child: Text(
                                l10n.pairSignInWithQr,
                                style: TextStyle(
                                  color: MacPalette.accent,
                                  fontSize: hintSize,
                                ),
                              ),
                            ),
                          if (showResetEntry)
                            TextButton(
                              onPressed: () => setState(() {
                                _mode = _AuthMode.resetPassword;
                                _error = null;
                                _info = null;
                              }),
                              child: Text(
                                l10n.forgotPassword,
                                style: TextStyle(
                                  color: MacPalette.textSecondary,
                                  fontSize: hintSize,
                                ),
                              ),
                            ),
                          TextButton(
                            onPressed: _openPrivacyNotice,
                            child: Text(
                              l10n.privacy,
                              style: TextStyle(
                                color: MacPalette.textSecondary,
                                fontSize: hintSize,
                              ),
                            ),
                          ),
                        ],
                      ),
                    if (showRegisterToggle || _mode != _AuthMode.login) ...[
                      const SizedBox(height: 4),
                      Center(
                        child: GestureDetector(
                          onTap: _loading
                              ? null
                              : () => setState(() {
                                  _mode = _mode == _AuthMode.login
                                      ? _AuthMode.register
                                      : _AuthMode.login;
                                  _error = null;
                                  _info = null;
                                }),
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Text(
                                _mode == _AuthMode.login
                                    ? l10n.noAccountCreateOne
                                    : l10n.haveAnAccountSignIn,
                                style: TextStyle(
                                  fontSize: hintSize,
                                  color: MacPalette.textSecondary,
                                ),
                              ),
                            ),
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
      ),
    );
    if (!isMobile) return screen;
    return UiDensity(touch: true, child: PhoneTypeScale(child: screen));
  }
}

/// "I have read and agree to the Terms of Service" with a link to the terms.
class _TermsConsent extends StatelessWidget {
  const _TermsConsent({
    required this.accepted,
    required this.fontSize,
    required this.onChanged,
    required this.onOpen,
  });

  final bool accepted;
  final double fontSize;
  final ValueChanged<bool>? onChanged;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: fontSize,
      color: MacPalette.textSecondary,
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Checkbox(
          key: const ValueKey('terms-checkbox'),
          value: accepted,
          onChanged: onChanged == null ? null : (v) => onChanged!(v ?? false),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
        ),
        Flexible(
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('${l10n.termsAgreePrefix} ', style: style),
              InkWell(
                onTap: onOpen,
                child: Text(
                  l10n.termsOfService,
                  style: style.copyWith(
                    color: MacPalette.accent,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
