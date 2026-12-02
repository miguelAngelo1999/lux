import 'package:flutter/material.dart';
import 'package:lux/theme.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/widget/lux_icons.dart';

/// Requests macOS notification permission; if macOS already denied permission
/// (or an ad-hoc build requires toggling in System Settings), opens
/// System Settings → Notifications and shows a concise hint in the content pane.
Future<bool> enableMacOSNotifications(
  BuildContext context, {
  GlobalKey<ScaffoldMessengerState>? messengerKey,
  Notifier? notifierInstance,
}) async {
  final n = notifierInstance ?? notifier;
  if (!n.isMacOSPlatform) return true;

  final granted = await n.requestMacOSNotificationPermission();
  if (!context.mounted) return granted;

  final messenger =
      messengerKey?.currentState ?? ScaffoldMessenger.maybeOf(context);
  if (granted) {
    messenger
      ?..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(tl(context, 'Notifications enabled')),
          duration: const Duration(seconds: 3),
        ),
      );
    return true;
  }

  await n.openMacOSNotificationSettings();
  if (!context.mounted) return false;
  messenger
    ?..clearSnackBars()
    ..showSnackBar(
      SnackBar(
        content: Text(
          tl(
            context,
            'Turn on Allow Notifications for Lux in System Settings',
          ),
        ),
        duration: const Duration(seconds: 8),
      ),
    );
  return false;
}

/// First-install prompt asking macOS users to allow notifications.
/// Dismissing with "Not Now" still keeps the sidebar button visible whenever
/// macOS notifications remain off so the user can enable them later.
Future<void> showMacOSNotificationPromptDialog(
  BuildContext context, {
  GlobalKey<ScaffoldMessengerState>? messengerKey,
  Notifier? notifierInstance,
}) async {
  if (!context.mounted) return;
  final tokens = LuxTokens.of(context);

  final allow = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Row(
        children: [
          LuxIcon(LuxGlyph.bell, size: 20, color: tokens.cobalt),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              tl(ctx, 'Allow Notifications'),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Text(
          tl(
            ctx,
            'Allow Lux to notify you about app updates, automatic proxy switches, and connection alerts.',
          ),
          style: TextStyle(fontSize: 13, color: tokens.textSecondary),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('macos-notif-prompt-later'),
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(tl(ctx, 'Not Now')),
        ),
        FilledButton(
          key: const Key('macos-notif-prompt-allow'),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(tl(ctx, 'Allow Notifications')),
        ),
      ],
    ),
  );

  if (allow == true && context.mounted) {
    await enableMacOSNotifications(
      context,
      messengerKey: messengerKey,
      notifierInstance: notifierInstance,
    );
  }
}
