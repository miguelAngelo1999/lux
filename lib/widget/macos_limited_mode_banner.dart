import 'package:flutter/material.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/model/app.dart';
import 'package:lux/util/t_text.dart';
import 'package:provider/provider.dart';

/// Non-blocking macOS banner shown when the user declined (or could not
/// approve) the one-time admin elevation and Lux fell back to non-elevated
/// System (Local Proxy) mode.
///
/// Explains what works without admin and provides a "Set up Full Mode (Admin)"
/// button that re-triggers the one-time elevation and clears the banner on
/// success. Mirrors [WindowsServiceBanner].
class MacosLimitedModeBanner extends StatefulWidget {
  final CoreManager coreManager;

  const MacosLimitedModeBanner({super.key, required this.coreManager});

  @override
  State<MacosLimitedModeBanner> createState() => _MacosLimitedModeBannerState();
}

class _MacosLimitedModeBannerState extends State<MacosLimitedModeBanner> {
  bool _dismissed = false;
  bool _enabling = false;

  Future<void> _enable() async {
    if (_enabling) return;
    setState(() => _enabling = true);
    try {
      final ok = await widget.coreManager.enableMacosFullMode();
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.showSnackBar(SnackBar(
        content: TText(ok
            ? 'Full Mode enabled. System Proxy and TUN are now available.'
            : 'Admin setup cancelled. Continuing in Local Proxy mode.'),
        duration: const Duration(seconds: 4),
      ));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text('$e'),
        backgroundColor: Colors.red,
      ));
    } finally {
      if (mounted) setState(() => _enabling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final limited =
        context.select<AppStateModel, bool>((m) => m.macosLimitedMode);
    if (!limited || _dismissed) {
      return const SizedBox.shrink();
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = isDark
        ? Colors.amber.shade900.withAlpha(55)
        : Colors.amber.shade50;
    final borderColor = isDark
        ? Colors.amber.shade700.withAlpha(140)
        : Colors.amber.shade300;
    final iconColor = isDark ? Colors.amber.shade300 : Colors.amber.shade900;
    final textColor = isDark ? Colors.amber.shade100 : Colors.amber.shade900;

    return Container(
      key: const Key('macos_limited_mode_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: bgColor,
        border: Border(bottom: BorderSide(color: borderColor)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              Icons.admin_panel_settings_outlined,
              size: 18,
              color: iconColor,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                TText(
                  'Running without admin privileges',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: textColor,
                  ),
                ),
                const SizedBox(height: 3),
                TText(
                  'Working now: Local Proxy (127.0.0.1:1090) and session environment variables are active.',
                  style: TextStyle(fontSize: 11.5, color: textColor),
                ),
                const SizedBox(height: 2),
                TText(
                  'System Proxy and TUN mode need a one-time Admin setup.',
                  style: TextStyle(fontSize: 11.5, color: textColor),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(
            key: const Key('macos_banner_enable_btn'),
            onPressed: _enabling ? null : _enable,
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              minimumSize: const Size(0, 32),
              textStyle: const TextStyle(fontSize: 12),
            ),
            child: _enabling
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const TText('Set up Full Mode (Admin)'),
          ),
          const SizedBox(width: 4),
          IconButton(
            key: const Key('macos_banner_dismiss_btn'),
            icon: Icon(Icons.close, size: 16, color: iconColor),
            tooltip: tl(context, 'Dismiss'),
            padding: const EdgeInsets.all(4),
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: () => setState(() => _dismissed = true),
          ),
        ],
      ),
    );
  }
}
