part of 'preferences_view.dart';

String _friendlyError(Object e) =>
    e.toString().replaceFirst(RegExp(r'^(HttpException|Exception):\s*'), '');

class _ChangePasswordDialog extends StatefulWidget {
  final DropDrawerController controller;
  final bool hasPassword;

  const _ChangePasswordDialog({
    required this.controller,
    required this.hasPassword,
  });

  @override
  State<_ChangePasswordDialog> createState() => _ChangePasswordDialogState();
}

class _ChangePasswordDialogState extends State<_ChangePasswordDialog> {
  final _currentCtrl = TextEditingController();
  final _newCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _currentCtrl.dispose();
    _newCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final current = _currentCtrl.text;
    final next = _newCtrl.text;
    final confirm = _confirmCtrl.text;
    if (widget.hasPassword && current.isEmpty) {
      setState(() => _error = l10n.currentPassword);
      return;
    }
    if (next.length < 6) {
      setState(() => _error = l10n.newPasswordHint);
      return;
    }
    if (next != confirm) {
      setState(() => _error = l10n.passwordsDoNotMatch);
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.controller.changeOwnPassword(
        currentPassword: widget.hasPassword ? current : null,
        newPassword: next,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = _friendlyError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: MacPalette.elevatedBg,
      title: Text(
        widget.hasPassword ? l10n.changePassword : l10n.setPassword,
        style: TextStyle(color: MacPalette.textPrimary, fontSize: 16),
      ),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 300,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.hasPassword) ...[
                TextField(
                  controller: _currentCtrl,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: l10n.currentPassword,
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
              ],
              TextField(
                controller: _newCtrl,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: l10n.newPassword,
                  hintText: l10n.newPasswordHint,
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _confirmCtrl,
                obscureText: true,
                onSubmitted: (_) => _submitting ? null : _submit(),
                decoration: InputDecoration(
                  labelText: l10n.confirmNewPassword,
                  isDense: true,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: TextStyle(color: MacPalette.red, fontSize: 12),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.save),
        ),
      ],
    );
  }
}

class _BindEmailDialog extends StatefulWidget {
  final DropDrawerController controller;
  final String initialEmail;

  const _BindEmailDialog({
    required this.controller,
    required this.initialEmail,
  });

  @override
  State<_BindEmailDialog> createState() => _BindEmailDialogState();
}

class _BindEmailDialogState extends State<_BindEmailDialog> {
  late final TextEditingController _emailCtrl =
      TextEditingController(text: widget.initialEmail);
  final _codeCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  Timer? _cooldownTimer;
  int _cooldownSeconds = 0;

  /// The recovery email can only change with the current password (accounts
  /// without one must have signed in recently; the server enforces both).
  bool get _needsPassword => widget.controller.accountInfo?.hasPassword ?? false;
  bool _sending = false;
  bool _submitting = false;
  String? _error;
  String? _info;

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _emailCtrl.dispose();
    _codeCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  void _startCooldown() {
    _cooldownTimer?.cancel();
    setState(() => _cooldownSeconds = 60);
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _cooldownSeconds <= 1) {
        timer.cancel();
        if (mounted) setState(() => _cooldownSeconds = 0);
      } else {
        setState(() => _cooldownSeconds--);
      }
    });
  }

  Future<void> _sendCode() async {
    final email = _emailCtrl.text.trim();
    if (email.isEmpty) {
      setState(() => _error = l10n.emailAddressLabel);
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
      _info = null;
    });
    try {
      await widget.controller.sendBindEmailCode(email);
      if (!mounted) return;
      _startCooldown();
      setState(() {
        _sending = false;
        _info = l10n.verificationCodeSent;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _sending = false;
          _error = _friendlyError(e);
        });
      }
    }
  }

  Future<void> _submit() async {
    final email = _emailCtrl.text.trim();
    final code = _codeCtrl.text.trim();
    if (email.isEmpty || code.isEmpty) {
      setState(() => _error = l10n.verificationCodeLabel);
      return;
    }
    if (_needsPassword && _passwordCtrl.text.isEmpty) {
      setState(() => _error = l10n.currentPassword);
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.controller.confirmBindEmail(
        email: email,
        code: code,
        currentPassword: _needsPassword ? _passwordCtrl.text : null,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = _friendlyError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasInitial = widget.initialEmail.isNotEmpty;
    return AlertDialog(
      backgroundColor: MacPalette.elevatedBg,
      title: Text(
        hasInitial ? l10n.changeEmail : l10n.bindEmail,
        style: TextStyle(color: MacPalette.textPrimary, fontSize: 16),
      ),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _emailCtrl,
                keyboardType: TextInputType.emailAddress,
                decoration: InputDecoration(
                  labelText: l10n.emailAddressLabel,
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _codeCtrl,
                      keyboardType: TextInputType.number,
                      onSubmitted: (_) => _submitting ? null : _submit(),
                      decoration: InputDecoration(
                        labelText: l10n.verificationCodeLabel,
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: (_sending || _cooldownSeconds > 0)
                        ? null
                        : _sendCode,
                    child: Text(
                      _cooldownSeconds > 0
                          ? l10n.resendCodeCountdown(_cooldownSeconds)
                          : l10n.sendCode,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
              if (_needsPassword) ...[
                const SizedBox(height: 10),
                TextField(
                  controller: _passwordCtrl,
                  obscureText: true,
                  autofillHints: const [AutofillHints.password],
                  onSubmitted: (_) => _submitting ? null : _submit(),
                  decoration: InputDecoration(
                    labelText: l10n.currentPassword,
                    isDense: true,
                  ),
                ),
              ],
              if (_info != null) ...[
                const SizedBox(height: 10),
                Text(
                  _info!,
                  style: TextStyle(color: MacPalette.green, fontSize: 12),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: TextStyle(color: MacPalette.red, fontSize: 12),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.save),
        ),
      ],
    );
  }
}

class _DeleteAccountDialog extends StatefulWidget {
  final DropDrawerController controller;
  final String username;
  final bool hasPassword;

  const _DeleteAccountDialog({
    required this.controller,
    required this.username,
    required this.hasPassword,
  });

  @override
  State<_DeleteAccountDialog> createState() => _DeleteAccountDialogState();
}

class _DeleteAccountDialogState extends State<_DeleteAccountDialog> {
  final _inputCtrl = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  bool get _canSubmit {
    if (_submitting) return false;
    final val = _inputCtrl.text.trim();
    if (widget.hasPassword) return _inputCtrl.text.isNotEmpty;
    return val == widget.username && widget.username.isNotEmpty;
  }

  Future<void> _submit() async {
    if (!_canSubmit) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.controller.deleteOwnAccount(
        password: widget.hasPassword ? _inputCtrl.text : null,
        confirmUsername: widget.hasPassword ? null : _inputCtrl.text.trim(),
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = _friendlyError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: MacPalette.elevatedBg,
      title: Text(
        l10n.deleteAccount,
        style: TextStyle(color: MacPalette.red, fontSize: 16),
      ),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: MacPalette.red.withValues(alpha: 0.12),
                  borderRadius: DrawerStyle.controlRadius,
                  border: Border.all(
                    color: MacPalette.red.withValues(alpha: 0.35),
                    width: DrawerStyle.stroke(context),
                  ),
                ),
                child: Text(
                  l10n.deleteAccountWarning,
                  style: TextStyle(
                    fontSize: 12,
                    color: MacPalette.textPrimary,
                    height: 1.4,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _inputCtrl,
                obscureText: widget.hasPassword,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _canSubmit ? _submit() : null,
                decoration: InputDecoration(
                  labelText: widget.hasPassword
                      ? l10n.enterPasswordToDelete
                      : l10n.enterUsernameToDelete(widget.username),
                  isDense: true,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: TextStyle(color: MacPalette.red, fontSize: 12),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _canSubmit ? _submit : null,
          style: FilledButton.styleFrom(
            backgroundColor: MacPalette.red,
            foregroundColor: MacPalette.onAccent,
          ),
          child: _submitting
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.confirmDeleteAccount),
        ),
      ],
    );
  }
}
