import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/teams.dart';
import '../state/drawer_controller.dart';
import 'phone_page.dart';
import 'teams_view.dart';
import 'theme.dart';

/// A team's share-page branding: name, colors, logo and custom domain
/// (docs/TEAMS.md §12). Team admins edit it; the owner's plan must allow it.
class TeamBrandingView extends StatefulWidget {
  const TeamBrandingView({
    super.key,
    required this.controller,
    required this.team,
    required this.onBack,
  });

  final DropDrawerController controller;
  final TeamInfo team;
  final VoidCallback onBack;

  @override
  State<TeamBrandingView> createState() => _TeamBrandingViewState();
}

class _TeamBrandingViewState extends State<TeamBrandingView> {
  static const _maxLogoBytes = 256 * 1024;

  final _name = TextEditingController();
  final _accent = TextEditingController();
  final _background = TextEditingController();
  final _domain = TextEditingController();
  TeamBranding? _branding;
  bool _saving = false;

  DropDrawerController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    for (final field in [_name, _accent, _background, _domain]) {
      field.dispose();
    }
    super.dispose();
  }

  void _show(TeamBranding b) {
    _name.text = b.displayName;
    _accent.text = b.accentColor ?? '';
    _background.text = b.backgroundColor ?? '';
    _domain.text = b.customDomain ?? '';
    setState(() => _branding = b);
  }

  Future<void> _load() async {
    final b = await c.loadTeamBranding(widget.team.id);
    if (mounted && b != null) _show(b);
  }

  Future<void> _save() async {
    if (!isBrandColor(_accent.text) || !isBrandColor(_background.text)) {
      c.setBanner(l10n.brandColorInvalid);
      return;
    }
    setState(() => _saving = true);
    final saved = await c.saveTeamBranding(
      widget.team.id,
      displayName: _name.text,
      accentColor: _accent.text,
      backgroundColor: _background.text,
      customDomain: _domain.text,
    );
    if (!mounted) return;
    setState(() => _saving = false);
    if (saved != null) {
      _show(saved);
      c.setBanner(l10n.brandSaved);
    }
  }

  Future<void> _pickLogo() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp'],
    );
    final path = result?.files.single.path;
    if (path == null) return;
    final file = File(path);
    if (await file.length() > _maxLogoBytes) {
      c.setBanner(l10n.brandLogoTooLarge);
      return;
    }
    final saved = await c.uploadTeamLogo(
      widget.team.id,
      await file.readAsBytes(),
    );
    if (mounted && saved != null) setState(() => _branding = saved);
  }

  Future<void> _removeLogo() async {
    final saved = await c.deleteTeamLogo(widget.team.id);
    if (mounted && saved != null) setState(() => _branding = saved);
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    String? hint,
    bool enabled = true,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: TextField(
        controller: controller,
        enabled: enabled,
        style: const TextStyle(fontSize: 13),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          isDense: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final b = _branding;
    final editable = b != null && b.allowed && widget.team.canManage;
    return AdaptivePage(
      title: l10n.brandTitle,
      desktopHeader: TeamPageHeader(
        controller: c,
        title: l10n.brandTitle,
        onBack: widget.onBack,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
        children: b == null
            ? [
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CupertinoActivityIndicator()),
                ),
              ]
            : [
                if (!b.allowed)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(
                      l10n.brandNotInPlan,
                      style: TextStyle(
                        fontSize: 12,
                        color: MacPalette.textSecondary,
                      ),
                    ),
                  ),
                TeamGroup(
                  header: l10n.brandPageSection,
                  children: [
                    _field(
                      l10n.brandName,
                      _name,
                      hint: widget.team.name,
                      enabled: editable,
                    ),
                    _field(
                      l10n.brandAccent,
                      _accent,
                      hint: '#2165d6',
                      enabled: editable,
                    ),
                    _field(
                      l10n.brandBackground,
                      _background,
                      hint: '#1f2430',
                      enabled: editable,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TeamGroup(
                  header: l10n.brandLogo,
                  children: [
                    TeamRow(
                      title: b.logoUrl == null
                          ? l10n.brandLogoChoose
                          : l10n.brandLogoReplace,
                      subtitle: l10n.brandLogoHint,
                      action: true,
                      onTap: editable ? () => unawaited(_pickLogo()) : null,
                    ),
                    if (b.logoUrl != null && editable)
                      TeamRow(
                        title: l10n.brandLogoRemove,
                        destructive: true,
                        onTap: () => unawaited(_removeLogo()),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                TeamGroup(
                  header: l10n.brandDomain,
                  children: [
                    _field(
                      l10n.brandDomainLabel,
                      _domain,
                      hint: 'files.example.com',
                      enabled: editable,
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    l10n.brandDomainHint,
                    style: TextStyle(
                      fontSize: 11,
                      color: MacPalette.textTertiary,
                    ),
                  ),
                ),
                if (editable) ...[
                  const SizedBox(height: 14),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      onPressed: _saving ? null : _save,
                      child: Text(l10n.brandSave),
                    ),
                  ),
                ],
              ],
      ),
    );
  }
}
