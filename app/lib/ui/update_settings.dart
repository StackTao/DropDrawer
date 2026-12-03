import 'package:flutter/material.dart';

import '../services/app_update_service.dart';
import '../state/app_update_controller.dart';
import 'phone_page.dart';
import 'theme.dart';
import '../l10n/l10n.dart';

/// "关于与更新" in Preferences: version, automatic checks and manual actions.
class UpdateSettings extends StatelessWidget {
  const UpdateSettings({super.key, required this.updates, required this.mobile});

  final AppUpdateController updates;
  final bool mobile;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) {
        final installed = updates.installed;
        final version = installed?.version;
        if (mobile) return _buildPhone(version?.toString());
        final update = updates.update;
        final manual = updates.manualPackage != null;
        final available = update != null && !updates.busy;
        final note = TextStyle(fontSize: 11, color: MacPalette.textSecondary);
        final linkStyle = TextButton.styleFrom(
          minimumSize: const Size(0, 30),
          padding: const EdgeInsets.symmetric(horizontal: 4),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: MacPalette.accent,
          textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(fontSize: 12),
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  Text(
                    version == null ? 'DropDrawer' : 'DropDrawer $version',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: MacPalette.textPrimary,
                    ),
                  ),
                  TextButton(
                    style: linkStyle,
                    onPressed: updates.openReleasePage,
                    child: Text(update == null ? l10n.releases : l10n.releaseNotes),
                  ),
                ],
              ),
              Semantics(
                liveRegion: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (available)
                      Text(
                        update.manualOnly
                            ? l10n.versionIsAvailable(update.version)
                            : l10n.availableUpdateSize(update.version, _megabytes(update)),
                        style: TextStyle(fontSize: 12, color: MacPalette.textPrimary),
                      ),
                    if (available && updates.phase == UpdatePhase.failed)
                      const SizedBox(height: 4),
                    if (!available || updates.phase != UpdatePhase.available)
                      Text(_status(), style: note),
                  ],
                ),
              ),
              if (updates.phase == UpdatePhase.checking ||
                  updates.phase == UpdatePhase.downloading) ...[
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: updates.progress,
                    minHeight: 3,
                    backgroundColor: MacPalette.fill(0.1),
                    color: MacPalette.accent,
                  ),
                ),
              ],
              if (!updates.busy && (manual || update != null)) ...[
                const SizedBox(height: 10),
                FilledButton(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: manual ? updates.openManualPackage : updates.install,
                  child: Text(manual
                      ? l10n.openInstaller
                      : update!.manualOnly
                          ? l10n.manualDownload
                          : l10n.updateAndRestart),
                ),
              ],
              if (updates.canUpdate) ...[
                Divider(height: 18, color: MacPalette.hairline),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  children: [
                    MergeSemantics(
                      child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          AdaptiveSwitch(
                            value: updates.autoCheck,
                            onChanged: updates.setAutoCheck,
                          ),
                          Text(l10n.checkAutomatically, style: note),
                        ],
                      ),
                    ),
                    if (!updates.busy)
                      TextButton(
                        style: linkStyle,
                        onPressed: () => updates.check(),
                        child: Text(l10n.checkForUpdates),
                      ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  /// Phones: a settings group with the version, the automatic-check switch
  /// and action rows; the status reads as the group's footer.
  Widget _buildPhone(String? version) {
    final busy = updates.busy;
    return PhoneSection(
      header: l10n.aboutUpdates,
      footer: _status(),
      children: [
        PhoneRow(title: 'DropDrawer', value: version ?? '—'),
        if (updates.canUpdate)
          PhoneRow(
            title: l10n.checkForUpdatesAutomatically,
            trailing: AdaptiveSwitch(
              value: updates.autoCheck,
              onChanged: updates.setAutoCheck,
            ),
          ),
        if (updates.phase == UpdatePhase.checking ||
            updates.phase == UpdatePhase.downloading)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: updates.progress,
                minHeight: 3,
                backgroundColor: MacPalette.fill(0.1),
                color: MacPalette.accent,
              ),
            ),
          ),
        if (updates.update != null && updates.manualPackage == null)
          PhoneRow(
            title: _installLabel(updates.update!),
            action: true,
            onTap: busy ? null : updates.install,
          ),
        if (updates.manualPackage != null)
          PhoneRow(
            title: l10n.openInstaller,
            action: true,
            onTap: updates.openManualPackage,
          ),
        if (updates.canUpdate)
          PhoneRow(
            title: l10n.checkForUpdates,
            action: true,
            onTap: busy ? null : () => updates.check(),
          ),
        PhoneRow(
          title: updates.update == null ? l10n.releases : l10n.releaseNotes,
          action: true,
          onTap: updates.openReleasePage,
        ),
      ],
    );
  }

  String _megabytes(AppUpdate update) =>
      (update.package.size / 1048576).toStringAsFixed(1);

  String _installLabel(AppUpdate update) => update.manualOnly
      ? l10n.manualDownload
      : l10n.updateToMb(update.version, _megabytes(update));

  String _status() {
    final installed = updates.installed;
    if (installed == null) return l10n.readingVersion;
    if (updates.platform == UpdatePlatform.unsupported) {
      return l10n.getNewVersionsForThisPlatform;
    }
    if (!installed.isRelease) {
      return l10n.developmentBuildNoReleaseTagAt;
    }
    return switch (updates.phase) {
      UpdatePhase.idle => updates.autoCheck ? l10n.checksForANewVersionOnce : l10n.automaticChecksAreOff,
      UpdatePhase.checking => l10n.checkingForUpdates,
      UpdatePhase.upToDate => updates.hasNewerReleaseForOtherPlatforms
          ? l10n.aNewVersionWasReleasedBut
          : l10n.youReUpToDate,
      UpdatePhase.available => updates.update!.manualOnly
          ? l10n.versionIsAvailable(updates.update!.version)
          : l10n.versionIsReadyToInstall(updates.update!.version),
      UpdatePhase.downloading =>
        l10n.downloadingAndVerifyingProgress(((updates.progress ?? 0) * 100).round()),
      UpdatePhase.installing => updates.platform.isDesktop
          ? l10n.installingDropdrawerWillRestartAutomatically2
          : (updates.message ?? l10n.openingTheSystemInstaller2),
      UpdatePhase.failed => updates.message ?? l10n.updateFailedTryAgain,
    };
  }
}
