import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/home.dart';
import 'package:lux/model/app.dart';
import 'package:lux/theme.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/visual_performance.dart';
import 'package:lux/util/window_surface.dart';
import 'package:provider/provider.dart';

import 'l10n/app_localizations.dart';

class App extends StatefulWidget {
  final ThemeMode theme;
  final Locale defaultLocal;
  final ClientMode clientMode;
  final bool advancedMode;
  final VisualEffectsMode visualEffectsMode;

  /// True when the OS launched Lux at login/restart (not a user-initiated open).
  /// Defaults to false so existing callers/tests stay backwards-compatible.
  final bool isLaunchFromStartUp;

  const App(
    this.theme,
    this.defaultLocal,
    this.clientMode, {
    super.key,
    this.advancedMode = false,
    this.visualEffectsMode = VisualEffectsMode.auto,
    this.isLaunchFromStartUp = false,
  });

  @override
  State<App> createState() => _App();
}

class _App extends State<App> with WidgetsBindingObserver {
  late AppStateModel appState = AppStateModel(
    widget.theme,
    widget.defaultLocal,
    advancedMode: widget.advancedMode,
    visualEffectsMode: widget.visualEffectsMode,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WindowSurfaceBridge.setWindowVisible(!widget.isLaunchFromStartUp);
    WindowSurfaceBridge.syncAppearance(widget.theme);
    WindowSurfaceBridge.listenTierChanges(appState.updateSurfaceTier);
    WindowSurfaceBridge.queryTier().then(appState.updateSurfaceTier);
    WindowSurfaceBridge.queryWindowVisible().then((visible) {
      if (visible != null) {
        WindowSurfaceBridge.setWindowVisible(visible);
      }
    });
    probeHardwareVisualProfile().then((profile) {
      if (mounted) {
        appState.updateHardwareProfile(profile);
      }
    });
  }

  @override
  void didChangeAccessibilityFeatures() {
    appState.updateReduceMotion(
      WidgetsBinding
          .instance.platformDispatcher.accessibilityFeatures.disableAnimations,
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (context) => appState,
      child: Consumer<AppStateModel>(
        builder: (context, appState, child) => MaterialApp(
          themeMode: appState.theme,
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          home: Home(
            widget.clientMode,
            isLaunchFromStartUp: widget.isLaunchFromStartUp,
          ),
          onGenerateTitle: (context) {
            initTr(context);
            return 'Lux';
          },
          locale: appState.locale,
          localizationsDelegates: [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: [
            Locale('en'),
            Locale('zh'),
            Locale('pt'),
            Locale('es'),
            Locale('it'),
            Locale('fil'),
          ],
        ),
      ),
    );
  }
}
