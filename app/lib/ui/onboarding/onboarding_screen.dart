import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/drawer_controller.dart';
import '../theme.dart';

/// Three short pages shown once before the first sign-in: what the drawer
/// is, how files travel, and the one setup step this platform needs.
class OnboardingScreen extends StatefulWidget {
  final DropDrawerController controller;

  const OnboardingScreen({super.key, required this.controller});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingStep {
  final IconData icon;
  final String title;
  final String body;
  final Widget? action;

  const _OnboardingStep(this.icon, this.title, this.body, [this.action]);
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  static const _stepCount = 3;
  final _pages = PageController();
  int _page = 0;

  DropDrawerController get _c => widget.controller;
  bool get _isMobile => _c.windowService.isMobile;

  @override
  void initState() {
    super.initState();
    // The sign-in page follows in the same compact window, so it is not
    // shrunk again when this page goes away.
    unawaited(_c.windowService.setLoginVisible(true));
    unawaited(
      _c.windowService.refreshSystemSettings().then((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  List<_OnboardingStep> _steps() => [
    _OnboardingStep(
      Icons.move_to_inbox_outlined,
      l10n.onboardingDropTitle,
      _isMobile ? l10n.onboardingDropBodyPhone : l10n.onboardingDropBodyDesktop,
    ),
    _OnboardingStep(
      Icons.bolt_outlined,
      l10n.onboardingDirectTitle,
      l10n.onboardingDirectBody,
    ),
    _setupStep(),
  ];

  _OnboardingStep _setupStep() {
    final window = _c.windowService;
    if (_isMobile) {
      return _OnboardingStep(
        Icons.ios_share,
        l10n.onboardingShareTitle,
        l10n.onboardingShareBody,
      );
    }
    if (window.isLinux && !window.hasGlobalHotkeyPermission) {
      return _OnboardingStep(
        Icons.keyboard_outlined,
        l10n.onboardingHotkeyTitle,
        l10n.linuxShortcutGuide,
      );
    }
    if (!window.isWindowsLike && !window.hasGlobalHotkeyPermission) {
      return _OnboardingStep(
        Icons.keyboard_command_key,
        l10n.onboardingHotkeyTitle,
        l10n.onboardingHotkeyBodyMac(window.hotkeyLabel),
        TextButton(
          onPressed: () async {
            await window.requestAccessibilityPermission();
            if (mounted) setState(() {});
          },
          child: Text(
            l10n.grantAccessibility,
            style: TextStyle(color: MacPalette.accent),
          ),
        ),
      );
    }
    return _OnboardingStep(
      Icons.keyboard_command_key,
      l10n.onboardingHotkeyTitle,
      l10n.onboardingHotkeyBody(window.hotkeyLabel),
    );
  }

  void _next() {
    if (_page < _stepCount - 1) {
      unawaited(
        _pages.nextPage(
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
        ),
      );
    } else {
      unawaited(_c.finishOnboarding());
    }
  }

  @override
  Widget build(BuildContext context) {
    final steps = _steps();
    final last = _page == _stepCount - 1;
    return Scaffold(
      backgroundColor: MacPalette.background,
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: _isMobile ? 24 : 28,
            vertical: 16,
          ),
          child: Column(
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: last
                    ? const SizedBox(height: 40)
                    : TextButton(
                        onPressed: () => unawaited(_c.finishOnboarding()),
                        child: Text(
                          l10n.skip,
                          style: TextStyle(color: MacPalette.textSecondary),
                        ),
                      ),
              ),
              Expanded(
                child: PageView(
                  controller: _pages,
                  onPageChanged: (page) => setState(() => _page = page),
                  children: [
                    for (final step in steps)
                      _StepPage(step: step, large: _isMobile),
                  ],
                ),
              ),
              _Dots(count: _stepCount, current: _page),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                height: _isMobile ? 50 : 36,
                child: ElevatedButton(
                  onPressed: _next,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _isMobile
                        ? MacPalette.accent
                        : MacPalette.textPrimary,
                    foregroundColor: _isMobile
                        ? MacPalette.onAccent
                        : MacPalette.onTextPrimary,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(_isMobile ? 12 : 9),
                    ),
                  ),
                  child: Text(last ? l10n.getStarted : l10n.next),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StepPage extends StatelessWidget {
  final _OnboardingStep step;
  final bool large;

  const _StepPage({required this.step, required this.large});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: large ? 84 : 64,
              height: large ? 84 : 64,
              decoration: BoxDecoration(
                color: MacPalette.fill(0.08),
                shape: BoxShape.circle,
              ),
              child: Icon(
                step.icon,
                size: large ? 40 : 30,
                color: MacPalette.accent,
              ),
            ),
            SizedBox(height: large ? 28 : 20),
            Text(
              step.title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: large ? 24 : 18,
                fontWeight: FontWeight.w700,
                color: MacPalette.textPrimary,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              step.body,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: large ? 16 : 13,
                height: 1.45,
                color: MacPalette.textSecondary,
              ),
            ),
            if (step.action case final action?) ...[
              const SizedBox(height: 12),
              action,
            ],
          ],
        ),
      ),
    );
  }
}

class _Dots extends StatelessWidget {
  final int count;
  final int current;

  const _Dots({required this.count, required this.current});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < count; i++)
          AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            margin: const EdgeInsets.symmetric(horizontal: 3),
            width: i == current ? 18 : 6,
            height: 6,
            decoration: BoxDecoration(
              color: i == current ? MacPalette.accent : MacPalette.fill(0.2),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
      ],
    );
  }
}
