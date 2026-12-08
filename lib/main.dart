import 'dart:io';
import 'dart:ui';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lux/app.dart';
import 'package:lux/const/const.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/error.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/telemetry.dart' as telem;
import 'package:lux/util/utils.dart';
import 'package:lux/widget/error/release_mode_error_widget.dart';
import 'package:window_manager/window_manager.dart';

void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // ── Single-instance guard (macOS) ─────────────────────────────────────────
  // Windows single-instance is enforced atomically in windows/runner/main.cpp
  // via a Win32 kernel mutex before the Flutter engine starts.
  if (Platform.isMacOS) {
    try {
      final appDir = Platform.environment['HOME'] ?? '';
      final lockFile = File('$appDir/Library/Application Support/com.github.igoogolx.lux/1.0/lux_app.lock');
      final myPid = pid;
      if (await lockFile.exists()) {
        final content = await lockFile.readAsString();
        final existingPid = int.tryParse(content.trim());
        if (existingPid != null && existingPid != myPid) {
          // Check if the process is actually alive
          final check = await Process.run('kill', ['-0', existingPid.toString()]);
          if (check.exitCode == 0) {
            // Another instance is running — bring it to front and exit
            await Process.run('open', ['-a', '/Applications/Lux.app']);
            exit(0);
          }
        }
      }
      // Write our PID
      await lockFile.writeAsString(myPid.toString());
    } catch (_) {
      // Non-fatal — continue even if lock file can't be written
    }
  }
  // ────────────────────────────────────────────────────────────────────────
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
      final host = error.requestOptions.uri.host;
      final isLocalCore =
          host == '127.0.0.1' || host == 'localhost' || host == '::1' || host.isEmpty;
      if (isLocalCore &&
          (error.type == DioExceptionType.connectionError ||
              error.type == DioExceptionType.connectionTimeout ||
              error.type == DioExceptionType.receiveTimeout ||
              error.type == DioExceptionType.sendTimeout)) {
        debugPrint('Suppressed transient core DioException toast: $error');
        return true;
      }
      notifier.show(extractErrorMessage(error));
      return true;
    }
    notifier.show(extractErrorMessage(error));
    return true;
  };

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
      var isLaunchFromStartUp = (Platform.isWindows || Platform.isMacOS) &&
          args.contains(launchFromStartupArg);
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
    ));
  } catch (e) {
    await notifier.show("$e");
    exitApp();
  }
}
