import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'l10n/l10n.dart';
import 'state/drawer_controller.dart';
import 'services/app_log.dart';
import 'services/session_token_store.dart';
import 'services/launch_args.dart';
import 'ui/drawer_screen.dart';
import 'ui/login_screen.dart';
import 'ui/onboarding/onboarding_screen.dart';
import 'ui/theme.dart';

bool get _isMobile => Platform.isIOS || Platform.isAndroid;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await _startLog();
  if (_isMobile) {
    // Phones follow the system appearance; the desktop drawer is always dark.
    MacPalette.use(
      ui.PlatformDispatcher.instance.platformBrightness,
      trueBlack: Platform.isIOS,
      material: Platform.isAndroid,
    );
    _applySystemBars();
  }
  SharedPreferences? initialPrefs;
  String? initialToken;
  try {
    initialPrefs = await SharedPreferences.getInstance();
    initialToken = await SessionTokenStore.restore(initialPrefs);
  } catch (_) {}
  await initializeDateFormatting();
  AppLocale.apply(
    AppLanguage.fromId(initialPrefs?.getString(AppLocale.prefsKey)),
  );
  runApp(
    DropDrawerApp(
      initialPrefs: initialPrefs,
      initialToken: initialToken,
      launchFiles: filesFromLaunchArgs(args),
    ),
  );
}

Future<void> _startLog() async {
  try {
    final support = await getApplicationSupportDirectory();
    final log = AppLog(
      directory: Directory('${support.path}${Platform.pathSeparator}logs'),
    );
    log.installErrorHooks();
    log.info('started on ${Platform.operatingSystem}');
    AppLog.instance = log;
  } catch (e) {
    debugPrint('app log unavailable: $e');
  }
}

void _applySystemBars() {
  final light = MacPalette.isLight;
  SystemChrome.setSystemUIOverlayStyle(
    SystemUiOverlayStyle(
      // iOS: statusBarBrightness is the *background* brightness.
      statusBarBrightness: light ? Brightness.light : Brightness.dark,
      statusBarIconBrightness: light ? Brightness.dark : Brightness.light,
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: MacPalette.background,
      systemNavigationBarIconBrightness: light
          ? Brightness.dark
          : Brightness.light,
    ),
  );
}

class DropDrawerApp extends StatefulWidget {
  final SharedPreferences? initialPrefs;

  final String? initialToken;

  /// Files the system asked DropDrawer to add when it started it.
  final List<String> launchFiles;

  const DropDrawerApp({
    super.key,
    this.initialPrefs,
    this.initialToken,
    this.launchFiles = const [],
  });

  @override
  State<DropDrawerApp> createState() => _DropDrawerAppState();
}

class _DropDrawerAppState extends State<DropDrawerApp>
    with WidgetsBindingObserver {
  late final DropDrawerController _controller = DropDrawerController(
    initialPrefs: widget.initialPrefs,
    initialToken: widget.initialToken,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppLocale.changes.addListener(_onLocaleChanged);
    _controller.windowService.setNativeStrings(AppLocale.nativeStrings());
    unawaited(
      _controller.bootstrap().then((_) async {
        if (widget.launchFiles.isEmpty) return;
        await _controller.handleIncomingSharePayload(
          widget.launchFiles,
          const [],
        );
      }),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AppLocale.changes.removeListener(_onLocaleChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    if (!_isMobile) return;
    if (!MacPalette.use(
      ui.PlatformDispatcher.instance.platformBrightness,
      trueBlack: Platform.isIOS,
      material: Platform.isAndroid,
    )) {
      return;
    }
    _applySystemBars();
    _rebuildAll();
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    // Only matters while the language follows the system.
    AppLocale.apply(AppLocale.preference, locales);
  }

  void _onLocaleChanged() {
    _controller.windowService.setNativeStrings(AppLocale.nativeStrings());
    _rebuildAll();
  }

  void _rebuildAll() {
    if (!mounted) return;
    setState(() {});
    // Palette colors and strings are read during build, and widgets built
    // with `const` constructors are not rebuilt by a parent rebuild, so mark
    // every element.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      void markAll(Element element) {
        element.markNeedsBuild();
        element.visitChildren(markAll);
      }

      if (mounted) (context as Element).visitChildren(markAll);
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'DropDrawer',
      debugShowCheckedModeBanner: false,
      locale: AppLocale.locale,
      supportedLocales: AppLocale.supported,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ],
      theme: buildAppTheme(mobile: _isMobile, android: Platform.isAndroid),
      home: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          if (_controller.showOnboarding) {
            return OnboardingScreen(controller: _controller);
          }
          if (!_controller.isLoggedIn) {
            return LoginScreen(controller: _controller);
          }
          return DrawerScreen(controller: _controller);
        },
      ),
    );
  }
}
