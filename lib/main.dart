import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:lux/app.dart';
import 'package:lux/const/const.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/error.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/elevate.dart';
import 'package:lux/util/install_handoff.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/telemetry.dart' as telem;
import 'package:lux/util/utils.dart';
import 'package:lux/util/window_surface.dart';
import 'package:lux/widget/error/release_mode_error_widget.dart';
import 'package:window_manager/window_manager.dart';

void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Enforce a single authoritative machine-wide install in release mode:
  // - Windows: redirect stale AppData\Local\Programs\lux launches to Program Files.
  // - macOS:   redirect duplicate .app bundles to /Applications/Lux.app when
  //            Admin policy or %staff sudoers is configured, and remove any
  //            duplicate per-user LaunchAgent when the global one exists.
  if (await maybePerformInstallHandoff(
    args,
    isMacSudoersConfigured: () => isSudoersConfigured(),
  )) {
    exit(0);
  }
  if (Platform.isMacOS) {
    unawaited(cleanupDuplicateMacOsLaunchAgent());
  }
  final effectiveArgs = stripInstallHandoffArgs(args);

  // Single-instance is enforced atomically before Flutter starts:
  // - Windows: Win32 kernel mutex in windows/runner/main.cpp
  // - macOS:   POSIX kernel flock() in macos/Runner/AppDelegate.swift
  await notifier.ensureInitialized();

  final previousFlutterError = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    telem.telemetryCrash('flutter-error', details.exception, details.stack);
    if (previousFlutterError != null) {
      previousFlutterError(details);
    } else {
      FlutterError.presentError(details);
    }
  };

  PlatformDispatcher.instance.onError = (error, stack) {
    telem.telemetryCrash('uncaught-error', error, stack);
    if (error is DioException) {
      if (error.response?.data is Map<String, dynamic>) {
        final coreHttpError = CoreHttpError.fromJson(error.response?.data);
        if (coreHttpError.code == coreHttpErrorNotElevatedCode) {
          notifier.show(tr().notElevated);
        } else {
          notifier.show(coreHttpError.message);
        }
        return true;
      }
      // Transient localhost connection errors (e.g. while lux_core restarts or
      // is temporarily unreachable) are already handled by the watchdog — never
      // spam raw DioException/SocketException OS notification toasts.
      if (isTransientCoreConnectionError(error)) {
        debugPrint('Suppressed transient core DioException toast: $error');
        return true;
      }
      notifier.show(extractErrorMessage(error));
      return true;
    }
    if (isTransientCoreConnectionError(error)) {
      debugPrint('Suppressed transient connection error toast: $error');
      return true;
    }
    notifier.show(extractErrorMessage(error));
    return true;
  };

  // Whether the OS launched Lux at login/restart (vs. the user opening it).
  // Computed once here so it can be threaded into Home for the shared-computer
  // "prompt for credentials on login" feature as well as the show-window gate.
  final isLaunchFromStartUp = (Platform.isWindows || Platform.isMacOS) &&
      effectiveArgs.contains(launchFromStartupArg);
  if (isLaunchFromStartUp) {
    WindowSurfaceBridge.setWindowVisible(false);
  }

  try {
    await windowManager.ensureInitialized();

    WindowOptions windowOptions = WindowOptions(
      size: const Size(860, 660),
      minimumSize: const Size(640, 480),
      center: true,
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.hidden,
      windowButtonVisibility: Platform.isMacOS,
    );

    windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.setMinimumSize(const Size(640, 480));
      if (Platform.isMacOS) {
        await windowManager.setTitleBarStyle(
          TitleBarStyle.hidden,
          windowButtonVisibility: true,
        );
      }
      windowManager.center();
      if (!isLaunchFromStartUp) {
        windowManager.show();
      } else {
        notifier.show(tr().launchAtStartUpMessage);
      }
    });

    final (
      theme,
      clientMode,
      defaultLocaleValue,
      advancedMode,
      visualEffectsMode,
    ) = await (
      readTheme(),
      readClientMode(),
      getLocale(),
      readAdvancedMode(),
      readVisualEffectsMode(),
    ).wait;

    ErrorWidget.builder = (FlutterErrorDetails details) {
      return ReleaseModeErrorWidget(details: details);
    };

    runApp(App(
      theme,
      defaultLocaleValue,
      clientMode,
      advancedMode: advancedMode,
      visualEffectsMode: visualEffectsMode,
      isLaunchFromStartUp: isLaunchFromStartUp,
    ));
  } catch (e) {
    await notifier.show(extractErrorMessage(e));
    exitApp();
  }
}
