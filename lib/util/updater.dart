import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:version/version.dart';

import '../const/const.dart';
import '../core/core_config.dart';
import '../model/app.dart';
import 'app_log.dart';
import 'elevate.dart';
import 'telemetry.dart' as telem;

/// Result of an update check.
class UpdateInfo {
  final String latestVersion;
  final String currentVersion;
  final String notes;
  final String macOSUrl;
  final String windowsUrl;
  final bool hasUpdate;

  /// Expected digest and byte count of the installer for this platform.
  ///
  /// The appcast has always published these; nothing read them, so the only
  /// check on a download was that it exceeded 1MB. Releases update a Drive file
  /// in place under a fixed id, and Drive will serve a previously cached
  /// revision of that id for a while, so a download can return the *previous*
  /// release: still a valid 33MB DMG, still passes a size floor, and installs an
  /// older build over a newer one. Carrying the digest is what makes that
  /// detectable.
  final String sha256;
  final int size;
  final String channel;

  bool get isStable => channel.toLowerCase() == 'stable';

  const UpdateInfo({
    required this.latestVersion,
    required this.currentVersion,
    required this.notes,
    required this.macOSUrl,
    required this.windowsUrl,
    required this.hasUpdate,
    this.sha256 = '',
    this.size = 0,
    this.channel = 'stable',
  });
}

/// Streams [file] through sha256 rather than reading it whole.
///
/// The installer is tens of megabytes and this runs on the UI isolate, so
/// loading it into memory to hash it would be a visible stall.
Future<String> _sha256OfFile(File file) async {
  final captured = _DigestSink();
  final conv = sha256.startChunkedConversion(captured);
  await for (final chunk in file.openRead()) {
    conv.add(chunk);
  }
  conv.close();
  final digest = captured.value;
  if (digest == null) throw StateError('hashing produced no digest');
  return digest.toString();
}

/// Holds the single digest a chunked sha256 conversion emits on close.
///
/// package:convert has AccumulatorSink for this, but it is not a direct
/// dependency and pulling one in for four lines is not worth it.
class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Optional [ScaffoldMessenger] key scoped to the main content pane (excluding
/// the sidebar). Registered by [Dashboard] so update notifications and errors
/// never paint across the sidebar, even when triggered from Dashboard, Home,
/// AppSidebar, or root dialogs.
GlobalKey<ScaffoldMessengerState>? _updaterMessengerKey;

void setUpdaterMessengerKey(GlobalKey<ScaffoldMessengerState>? key) {
  _updaterMessengerKey = key;
}

void clearUpdaterMessengerKey(GlobalKey<ScaffoldMessengerState> key) {
  if (_updaterMessengerKey == key) {
    _updaterMessengerKey = null;
  }
}

ScaffoldMessengerState? _resolveUpdaterMessenger(BuildContext context) {
  final keyed = _updaterMessengerKey?.currentState;
  if (keyed != null && keyed.mounted) return keyed;
  return ScaffoldMessenger.maybeOf(context);
}

/// Surfaces a rejected download and offers the manual route.
void _reportBadDownload(BuildContext context, String message) {
  if (!context.mounted) return;
  _resolveUpdaterMessenger(context)?.showSnackBar(
    SnackBar(
      content: Text(message),
      backgroundColor: Colors.red,
      duration: const Duration(seconds: 12),
      action: SnackBarAction(
        label: 'Download manually',
        onPressed: () => launchUrl(Uri.parse(releasesPageUrl)),
      ),
    ),
  );
}

/// Picks the newest [UpdateInfo] across multiple appcast channels (e.g. beta +
/// stable when beta updates are enabled, so beta users still receive a newer
/// stable release whenever stable > beta).
UpdateInfo? pickNewestUpdate(Iterable<UpdateInfo?> candidates) {
  UpdateInfo? best;
  Version? bestVersion;
  for (final c in candidates) {
    if (c == null || c.latestVersion.isEmpty) continue;
    Version? parsed;
    try {
      parsed = Version.parse(c.latestVersion.split('+').first);
    } catch (_) {
      continue;
    }
    if (best == null || bestVersion == null) {
      best = c;
      bestVersion = parsed;
      continue;
    }
    final cmp = parsed.compareTo(bestVersion);
    if (cmp > 0 ||
        (cmp == 0 && c.hasUpdate && !best.hasUpdate) ||
        (cmp == 0 && c.hasUpdate == best.hasUpdate && c.isStable && !best.isStable)) {
      best = c;
      bestVersion = parsed;
    }
  }
  return best;
}

Future<UpdateInfo?> _fetchSingleAppcast(
  String baseUrl,
  String current, {
  int proxyPort = 1090,
}) async {
  HttpClient? client;
  HttpClient? client2;
  try {
    // Use Dart's HttpClient directly with proxy + SSL bypass
    client = HttpClient();
    client.badCertificateCallback = (_, __, ___) => true;
    client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort; DIRECT';

    // Add cache-busting only for GDrive URLs (query param approach)
    final cacheBust = baseUrl.contains('?') ? '&_t=' : '?_t=';
    final fetchUrl = baseUrl.contains('drive.usercontent.google.com')
        ? Uri.parse(
            '$baseUrl$cacheBust${DateTime.now().millisecondsSinceEpoch}')
        : Uri.parse(baseUrl);

    final request = await client.getUrl(fetchUrl);
    request.followRedirects = true;
    request.headers.set('Cache-Control', 'no-cache, no-store');
    request.headers.set('Pragma', 'no-cache');
    final response = await request.close().timeout(const Duration(seconds: 15));
    final body = await response.transform(const SystemEncoding().decoder).join();

    if (response.statusCode != 200) {
      debugPrint('[Updater] HTTP ${response.statusCode}');
      // Try without proxy (DIRECT) as fallback
      client.findProxy = (_) => 'DIRECT';
      final req2 = await client.getUrl(Uri.parse(baseUrl));
      req2.followRedirects = true;
      final resp2 = await req2.close().timeout(const Duration(seconds: 10));
      if (resp2.statusCode != 200) {
        await resp2.drain<void>();
        return null;
      }
      final body2 = await resp2.transform(const SystemEncoding().decoder).join();
      return _parseAppcast(body2, current);
    }
    appLog('UPDATE', 'appcast fetched status=${response.statusCode} body=${body.substring(0, body.length.clamp(0, 200))}');
    final result = _parseAppcast(body, current);

    // GDrive CDN sometimes serves a stale cached revision for ~30s after a new
    // upload, returning the previous version.  When the manual "Check" button
    // is tapped and the fetched version equals the current version (which means
    // "you are up to date" — but could be a cache hit), retry once after 3s
    // with a fresh timestamp to bust the CDN cache.
    if (result != null && !result.hasUpdate && baseUrl.contains('drive.usercontent.google.com')) {
      appLog('UPDATE', 'appcast returned same version as current — possible CDN cache hit, retrying in 3s');
      await Future.delayed(const Duration(seconds: 3));
      final retryUrl = Uri.parse('$baseUrl$cacheBust${DateTime.now().millisecondsSinceEpoch}');
      client2 = HttpClient();
      client2.badCertificateCallback = (_, __, ___) => true;
      client2.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort; DIRECT';
      final req2 = await client2.getUrl(retryUrl);
      req2.followRedirects = true;
      req2.headers.set('Cache-Control', 'no-cache, no-store');
      req2.headers.set('Pragma', 'no-cache');
      final resp2 = await req2.close().timeout(const Duration(seconds: 15));
      final body2 = await resp2.transform(const SystemEncoding().decoder).join();
      appLog('UPDATE', 'retry appcast fetched status=${resp2.statusCode} body=${body2.substring(0, body2.length.clamp(0, 200))}');
      return _parseAppcast(body2, current) ?? result;
    }

    return result;
  } catch (e) {
    debugPrint('[Updater] fetch $baseUrl failed: $e');
    return null;
  } finally {
    client?.close(force: true);
    client2?.close(force: true);
  }
}

/// Fetches the appcast.json from Google Drive and compares versions.
/// [proxyPort] is the local Lux proxy port (default 1090) — needed because
/// Dart's HttpClient doesn't pick up the system proxy in TUN/Mixed mode.
Future<UpdateInfo?> checkForUpdate({int proxyPort = 1090}) async {
  try {
    final pkg = await PackageInfo.fromPlatform();
    final current = pkg.version;

    // Use custom appcast URL if set in prefs; when beta updates are enabled,
    // check BOTH beta and stable appcasts and pick the newer version so beta
    // users automatically receive a newer stable release too.
    final customUrl = await readCustomAppcastUrl();
    final betaEnabled = await readBetaUpdatesEnabled();

    UpdateInfo? result;
    if (customUrl != null && customUrl.isNotEmpty) {
      result = await _fetchSingleAppcast(customUrl, current, proxyPort: proxyPort);
    } else if (betaEnabled) {
      final results = await Future.wait([
        _fetchSingleAppcast(betaAppcastUrl, current, proxyPort: proxyPort),
        _fetchSingleAppcast(appcastUrl, current, proxyPort: proxyPort),
      ]);
      result = pickNewestUpdate(results);
    } else {
      result = await _fetchSingleAppcast(appcastUrl, current, proxyPort: proxyPort);
    }

    if (result != null && !updateStateNotifier.value.isDownloading) {
      updateStateNotifier.value = UpdateState(
        stage: result.hasUpdate ? UpdateStage.available : UpdateStage.idle,
        updateInfo: result,
      );
    }

    return result;
  } catch (e) {
    debugPrint('[Updater] check failed: $e');
    return null;
  }
}

UpdateInfo? _parseAppcast(String body, String current) {
  try {
    final data = Map<String, dynamic>.from(
        const JsonDecoder().convert(body) as Map);

    final macos   = (data['macOS']   as Map?)?.cast<String, dynamic>() ?? {};
    final windows = (data['windows'] as Map?)?.cast<String, dynamic>() ?? {};

    // Per-platform version: each platform publishes independently on its own
    // schedule. Read windows.version / macOS.version first; fall back to the
    // legacy top-level "version" field so old appcast files still work.
    final platformData = Platform.isMacOS ? macos : windows;
    final latest = (platformData['version'] as String?)
        ?? (data['version'] as String?)
        ?? '';
    if (latest.isEmpty) return null;

    final macOSUrl   = (macos['url']   as String?) ?? '';
    final windowsUrl = (windows['url'] as String?) ?? '';

    // Only flag an update if this platform actually has a download URL.
    final platformUrl = Platform.isMacOS ? macOSUrl : windowsUrl;
    final hasUpdate = platformUrl.isNotEmpty &&
        Version.parse(latest).compareTo(Version.parse(current)) > 0;
    appLog('UPDATE', 'appcast parsed latest=$latest current=$current '
        'platformUrl=${platformUrl.isNotEmpty} hasUpdate=$hasUpdate');

    final platform = Platform.isMacOS ? macos : windows;

    return UpdateInfo(
      latestVersion:  latest,
      currentVersion: current,
      notes:          (data['notes'] as String?) ?? '',
      macOSUrl:       macOSUrl,
      windowsUrl:     windowsUrl,
      hasUpdate:      hasUpdate,
      sha256:         ((platform['sha256'] as String?) ?? '').toLowerCase(),
      size:           (platform['size'] as num?)?.toInt() ?? 0,
      channel:        ((data['channel'] as String?) ?? 'stable').toLowerCase(),
    );
  } catch (e) {
    debugPrint('[Updater] parse failed: $e');
    return null;
  }
}

enum UpdateStage {
  idle,
  checking,
  available,
  downloading,
  verifying,
  installing,
  failed,
}

class UpdateState {
  final UpdateStage stage;
  final double? progress;
  final String status;
  final String? errorMessage;
  final UpdateInfo? updateInfo;

  const UpdateState({
    this.stage = UpdateStage.idle,
    this.progress,
    this.status = '',
    this.errorMessage,
    this.updateInfo,
  });

  bool get isDownloading =>
      stage == UpdateStage.downloading ||
      stage == UpdateStage.verifying ||
      stage == UpdateStage.installing;

  bool get isFailed => stage == UpdateStage.failed;
}

final updateStateNotifier = ValueNotifier<UpdateState>(const UpdateState());

/// Tracks whether the modal [showUpdateProgressDialog] is currently visible so
/// inline progress surfaces (e.g. Settings → Updates) stay hidden behind the
/// dialog instead of showing duplicate progress bars simultaneously.
final updateProgressDialogOpenNotifier = ValueNotifier<bool>(false);

/// Shows a non-blocking snackbar notification that a new version is available.
/// Tapping "Update" starts the download progress in a second snackbar.
/// Does NOT block the interface — users can keep using Lux while it downloads.
Future<bool> showUpdateDialog(BuildContext context, UpdateInfo info) async {
  if (!context.mounted) return false;

  final lang = _getLang(context);
  final updateLabel    = _t(lang, 'Update',             'Update');
  final availableLabel = _t(lang, 'available',          'available');

  final messenger = _resolveUpdaterMessenger(context);
  if (messenger == null) return false;
  // Clear any stale snackbars (failed download, previous "available" notice)
  // before showing the new one so they don't stack.
  messenger.clearSnackBars();
  messenger.showSnackBar(
    SnackBar(
      content: Text('Lux ${info.latestVersion} $availableLabel'),
      duration: const Duration(seconds: 20),
      action: SnackBarAction(
        label: updateLabel,
        onPressed: () {
          messenger.hideCurrentSnackBar();
          startUpdate(context, info, showDialog: true);
        },
      ),
    ),
  );
  return false;
}

/// Opens a confirmation dialog offering the user to update now or later.
Future<void> showUpdateConfirmDialog(BuildContext context, UpdateInfo info) async {
  if (!context.mounted) return;
  final lang = _getLang(context);
  final updateTitle = _t(lang, 'Update available', 'Update available');
  final updateNowLabel = _t(lang, 'Update Now', 'Update Now');
  final laterLabel = _t(lang, 'Later', 'Later');

  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.system_update_alt, color: Colors.orange, size: 22),
          const SizedBox(width: 10),
          Expanded(child: Text('$updateTitle: v${info.latestVersion}')),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '${info.currentVersion}  →  ${info.latestVersion}',
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: (info.isStable ? Colors.green : Colors.orange).withAlpha(35),
                  border: Border.all(
                    color: (info.isStable ? Colors.green : Colors.orange).withAlpha(140),
                  ),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  info.isStable ? 'Stable' : 'Latest',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: info.isStable ? Colors.green : Colors.orange,
                  ),
                ),
              ),
            ],
          ),
          if (info.notes.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              constraints: const BoxConstraints(maxHeight: 180),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.grey.withAlpha(25),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: Colors.grey.withAlpha(50)),
              ),
              child: SingleChildScrollView(
                child: Text(info.notes, style: const TextStyle(fontSize: 12)),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text(laterLabel),
        ),
        FilledButton.icon(
          icon: const Icon(Icons.download, size: 16),
          label: Text(updateNowLabel),
          style: FilledButton.styleFrom(backgroundColor: Colors.orange),
          onPressed: () {
            Navigator.of(ctx).pop();
            startUpdate(context, info, showDialog: true);
          },
        ),
      ],
    ),
  );
}

/// Opens a progress dialog showing active download / installation state.
Future<void> showUpdateProgressDialog(BuildContext context, UpdateInfo info) async {
  if (!context.mounted) return;
  final lang = _getLang(context);
  final hideLabel = _t(lang, 'Hide to background', 'Hide to background');
  final retryLabel = _t(lang, 'Retry', 'Retry');

  updateProgressDialogOpenNotifier.value = true;
  try {
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      return ValueListenableBuilder<UpdateState>(
        valueListenable: updateStateNotifier,
        builder: (context, state, _) {
          final displayInfo = state.updateInfo ?? info;
          final progress = state.progress;
          final pct = progress != null ? (progress * 100).toInt() : null;
          final isFailed = state.isFailed;
          final statusText = state.status.isNotEmpty
              ? state.status
              : _t(lang, 'Downloading update...', 'Downloading update...');

          return AlertDialog(
            title: Row(
              children: [
                Icon(
                  isFailed ? Icons.error_outline : Icons.downloading,
                  color: isFailed ? Colors.red : Colors.orange,
                  size: 22,
                ),
                const SizedBox(width: 10),
                Expanded(child: Text('Lux ${displayInfo.latestVersion}')),
              ],
            ),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${displayInfo.currentVersion}  →  ${displayInfo.latestVersion}',
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 16),
                  if (!isFailed) ...[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: (progress == null || progress < 0.02) ? null : progress,
                        minHeight: 8,
                        backgroundColor: Colors.grey.withAlpha(50),
                        valueColor: const AlwaysStoppedAnimation<Color>(Colors.orange),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            statusText,
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (pct != null)
                          Text(
                            '$pct%',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: Colors.orange,
                            ),
                          ),
                      ],
                    ),
                  ] else ...[
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.red.withAlpha(25),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.red.withAlpha(60)),
                      ),
                      child: Text(
                        state.errorMessage ?? state.status,
                        style: const TextStyle(color: Colors.red, fontSize: 12),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              if (isFailed) ...[
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('Close'),
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.refresh, size: 16),
                  label: Text(retryLabel),
                  style: FilledButton.styleFrom(backgroundColor: Colors.orange),
                  onPressed: () => retryUpdate(
                    context,
                    state.updateInfo ?? info,
                    showDialog: false,
                  ),
                ),
              ] else ...[
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(hideLabel),
                ),
              ],
            ],
          );
        },
      );
    },
  );
  } finally {
    updateProgressDialogOpenNotifier.value = false;
  }
}

/// Optional test hooks so widget tests can exercise Retry without network I/O.
@visibleForTesting
Future<UpdateInfo?> Function()? debugAppcastFetcher;

@visibleForTesting
Future<void> Function(BuildContext, UpdateInfo, {bool showDialog})?
    debugRetryStartUpdate;

/// Re-fetches the live appcast before retrying a failed update so stale
/// in-memory [UpdateInfo] (e.g. an older SHA-256 after a new release overwrote
/// the fixed Google Drive binary) is replaced before downloading again.
Future<void> retryUpdate(
  BuildContext context,
  UpdateInfo staleInfo, {
  bool showDialog = false,
  @visibleForTesting Future<UpdateInfo?> Function()? appcastFetcher,
  @visibleForTesting
  Future<void> Function(BuildContext, UpdateInfo, {bool showDialog})?
      startUpdateFn,
}) async {
  if (updateStateNotifier.value.isDownloading ||
      updateStateNotifier.value.stage == UpdateStage.checking) {
    return;
  }

  final lang = _getLang(context);
  updateStateNotifier.value = UpdateState(
    stage: UpdateStage.checking,
    progress: 0.01,
    status: _t(lang, 'Preparing…', 'Preparing…'),
    updateInfo: staleInfo,
  );

  UpdateInfo? fresh;
  try {
    fresh = await (appcastFetcher ?? debugAppcastFetcher ?? checkForUpdate)();
  } catch (e) {
    appLog('UPDATE', 'retry appcast refresh failed: $e');
  }

  if (!context.mounted) return;

  if (fresh != null && !fresh.hasUpdate) {
    updateStateNotifier.value = UpdateState(
      stage: UpdateStage.idle,
      updateInfo: fresh,
    );
    _resolveUpdaterMessenger(context)?.hideCurrentSnackBar();
    return;
  }

  final targetInfo = (fresh != null && fresh.hasUpdate) ? fresh : staleInfo;
  final runner = startUpdateFn ?? debugRetryStartUpdate ?? startUpdate;
  await runner(context, targetInfo, showDialog: showDialog);
}

/// Begins downloading and installing the update, reporting state to [updateStateNotifier].
Future<void> startUpdate(
  BuildContext context,
  UpdateInfo info, {
  bool showDialog = false,
}) async {
  // Never allow restricted standard users on a managed shared PC to trigger updates.
  try {
    final appState = Provider.of<AppStateModel>(context, listen: false);
    if (appState.isRestrictedStandardUser) {
      appLog('UPDATE', 'blocked update attempt for restricted standard user');
      return;
    }
  } catch (_) {}

  if (updateStateNotifier.value.isDownloading) {
    if (showDialog && context.mounted) {
      showUpdateProgressDialog(context, info);
    }
    return;
  }

  final lang = _getLang(context);
  final preparingLabel = _t(lang, 'Preparing…', 'Preparing…');

  updateStateNotifier.value = UpdateState(
    stage: UpdateStage.downloading,
    progress: 0.01,
    status: preparingLabel,
    updateInfo: info,
  );

  if (showDialog && context.mounted) {
    unawaited(showUpdateProgressDialog(context, info));
  }

  double lastEmittedProgress = -1;
  DateTime lastEmittedAt = DateTime.fromMillisecondsSinceEpoch(0);
  try {
    await downloadAndInstall(
      context,
      info,
      onProgress: (p) {
        final now = DateTime.now();
        final clamped = p.clamp(0.0, 1.0);
        if (clamped < 1.0 &&
            (clamped - lastEmittedProgress) < 0.01 &&
            now.difference(lastEmittedAt) < const Duration(milliseconds: 100)) {
          return;
        }
        lastEmittedProgress = clamped;
        lastEmittedAt = now;
        final downloadingLabel =
            _t(lang, 'Downloading update...', 'Downloading update...');
        updateStateNotifier.value = UpdateState(
          stage: UpdateStage.downloading,
          progress: clamped,
          status: downloadingLabel,
          updateInfo: info,
        );
      },
      onStatusChange: (s) {
        UpdateStage stage = UpdateStage.downloading;
        final sLower = s.toLowerCase();
        if (sLower.contains('verif')) {
          stage = UpdateStage.verifying;
        } else if (sLower.contains('mount') ||
            sLower.contains('install') ||
            sLower.contains('updater')) {
          stage = UpdateStage.installing;
        }
        updateStateNotifier.value = UpdateState(
          stage: stage,
          progress: updateStateNotifier.value.progress,
          status: s,
          updateInfo: info,
        );
      },
    );

    // downloadAndInstall only returns without process exit on failure
    if (updateStateNotifier.value.isDownloading) {
      final failLabel = _t(lang, 'Download failed', 'Download failed');
      updateStateNotifier.value = UpdateState(
        stage: UpdateStage.failed,
        status: failLabel,
        errorMessage: 'Download or installation did not complete.',
        updateInfo: info,
      );
      if (!updateProgressDialogOpenNotifier.value && context.mounted) {
        _resolveUpdaterMessenger(context)
          ?..clearSnackBars()
          ..showSnackBar(SnackBar(
            content: Text('Lux ${info.latestVersion}: $failLabel'),
            action: SnackBarAction(
              label: _t(lang, 'Retry', 'Retry'),
              onPressed: () => retryUpdate(context, info, showDialog: true),
            ),
          ));
      }
    }
  } catch (e) {
    final failLabel = _t(lang, 'Download failed', 'Download failed');
    updateStateNotifier.value = UpdateState(
      stage: UpdateStage.failed,
      status: failLabel,
      errorMessage: e.toString(),
      updateInfo: info,
    );
    if (!updateProgressDialogOpenNotifier.value && context.mounted) {
      _resolveUpdaterMessenger(context)
        ?..clearSnackBars()
        ..showSnackBar(SnackBar(
          content: Text('Lux ${info.latestVersion}: $failLabel'),
          action: SnackBarAction(
            label: _t(lang, 'Retry', 'Retry'),
            onPressed: () => retryUpdate(context, info, showDialog: true),
          ),
        ));
    }
  }
}

String _getLang(BuildContext context) {
  try { return Localizations.localeOf(context).languageCode; } catch (_) { return 'en'; }
}

String _t(String lang, String key, String fallback) {
  const strings = <String, Map<String, String>>{
    'pt': {
      'Update': 'Atualizar',
      'available': 'disponível',
      'Update available': 'Atualização disponível',
      'Updating...': 'Atualizando...',
      'Update Now': 'Atualizar agora',
      'Later': 'Mais tarde',
      'Download & Install': 'Baixar e instalar',
      'Hide to background': 'Ocultar em segundo plano',
      'Downloading update...': 'Baixando atualização...',
      'Installing...': 'Instalando...',
      'Download failed': 'Falha no download',
      'Preparing…': 'Preparando…',
      'Retry': 'Tentar novamente',
    },
    'es': {
      'Update': 'Actualizar',
      'available': 'disponible',
      'Update available': 'Actualización disponible',
      'Updating...': 'Actualizando...',
      'Update Now': 'Actualizar ahora',
      'Later': 'Más tarde',
      'Download & Install': 'Descargar e instalar',
      'Hide to background': 'Ocultar em segundo plano',
      'Downloading update...': 'Descargando actualización...',
      'Installing...': 'Instalando...',
      'Download failed': 'Error al descargar',
      'Preparing…': 'Preparando…',
      'Retry': 'Reintentar',
    },
    'it': {
      'Update': 'Aggiorna',
      'available': 'disponibile',
      'Update available': 'Aggiornamento disponibile',
      'Updating...': 'Aggiornamento in corso...',
      'Update Now': 'Aggiorna ora',
      'Later': 'Più tardi',
      'Download & Install': 'Scarica e installa',
      'Hide to background': 'Nascondi in background',
      'Downloading update...': 'Download aggiornamento...',
      'Installing...': 'Installazione...',
      'Download failed': 'Download non riuscito',
      'Preparing…': 'Preparando…',
      'Retry': 'Riprova',
    },
    'fil': {
      'Update': 'I-update',
      'available': 'available',
      'Update available': 'May available na update',
      'Updating...': 'Nag-a-update...',
      'Update Now': 'I-update Ngayon',
      'Later': 'Mamaya',
      'Download & Install': 'I-download at i-install',
      'Hide to background': 'Itago sa background',
      'Downloading update...': 'Dina-download ang update...',
      'Installing...': 'Nag-i-install...',
      'Download failed': 'Nabigo ang pag-download',
      'Preparing…': 'Naghahanda…',
      'Retry': 'Subukang muli',
    },
    'zh': {
      'Update': '更新',
      'available': '可用',
      'Update available': '有新版本可用',
      'Updating...': '正在更新...',
      'Update Now': '立即更新',
      'Later': '稍后',
      'Download & Install': '下载并安装',
      'Hide to background': '后台运行',
      'Downloading update...': '正在下载更新...',
      'Installing...': '正在安装...',
      'Download failed': '下载失败',
      'Preparing…': '准备中…',
      'Retry': '重试',
    },
  };
  return strings[lang]?[key] ?? fallback;
}

/// Verifies [file]'s SHA-256 against [info.sha256].
///
/// If the digest mismatches [info] (e.g., a newer release overwrote the fixed
/// Google Drive binary after [info] was fetched), re-fetches the live appcast
/// once via [appcastFetcher] (defaulting to [checkForUpdate]) and returns the
/// refreshed [UpdateInfo] when the digest matches it, or `null` on mismatch.
@visibleForTesting
Future<UpdateInfo?> verifyDownloadedFileHash(
  File file,
  UpdateInfo info, {
  Future<UpdateInfo?> Function()? appcastFetcher,
}) async {
  final digest = await _sha256OfFile(file);
  if (digest == info.sha256) {
    appLog('UPDATE', 'sha256 verified: $digest');
    return info;
  }

  appLog('UPDATE',
      'sha256 mismatch: got $digest, appcast says ${info.sha256} — re-checking appcast');
  UpdateInfo? fresh;
  try {
    fresh = await (appcastFetcher ?? checkForUpdate)();
  } catch (e) {
    appLog('UPDATE', 'appcast refresh during hash verify failed: $e');
  }

  if (fresh != null &&
      fresh.sha256.isNotEmpty &&
      digest == fresh.sha256) {
    appLog('UPDATE',
        'sha256 verified against refreshed appcast v${fresh.latestVersion}: $digest');
    return fresh;
  }

  appLog('UPDATE',
      'sha256 mismatch: got $digest, appcast says ${info.sha256}, refreshed=${fresh?.sha256 ?? "none"} — refusing');
  return null;
}

/// Builds `hdiutil attach` arguments that mount [dmgPath] onto a private
/// [mountPoint] inside the app's temp directory instead of `/Volumes`.
///
/// Mounting under `/Volumes` and running `find /Volumes` traverses every
/// connected external/USB drive, which triggers macOS TCC's
/// `"Lux" would like to access files on a removable volume` prompt on every
/// update.
@visibleForTesting
List<String> buildMacOsDmgAttachArgs(String dmgPath, String mountPoint) => [
      'attach',
      dmgPath,
      '-nobrowse',
      '-noverify',
      '-noautoopen',
      '-mountpoint',
      mountPoint,
    ];

/// Finds `Lux.app` inside a private DMG [mountPoint] without touching `/Volumes`.
@visibleForTesting
Future<String?> findMacOsAppInMountPoint(String mountPoint) async {
  final direct = Directory('$mountPoint/Lux.app');
  if (await direct.exists()) return direct.path;
  final root = Directory(mountPoint);
  if (!await root.exists()) return null;
  await for (final entity in root.list(followLinks: false)) {
    if (entity is Directory) {
      if (entity.path.endsWith('/Lux.app')) return entity.path;
      final nested = Directory('${entity.path}/Lux.app');
      if (await nested.exists()) return nested.path;
    }
  }
  return null;
}

/// Downloads the DMG/EXE to a temp file and opens it.
Future<void> downloadAndInstall(
  BuildContext context,
  UpdateInfo info, {
  void Function(double progress)? onProgress,
  void Function(String status)? onStatusChange,
  @visibleForTesting Future<UpdateInfo?> Function()? appcastFetcher,
}) async {
  final url = Platform.isMacOS ? info.macOSUrl : info.windowsUrl;
  if (url.isEmpty) {
    await launchUrl(Uri.parse(releasesPageUrl));
    return;
  }

  try {
    final tmp  = await getTemporaryDirectory();
    final ext  = Platform.isMacOS ? '.dmg' : '.exe';
    final file = File('${tmp.path}/Lux-${info.latestVersion}$ext');

    // Delete any previously cached DMG for this version to force a fresh download.
    // Stale cached files cause the wrong app version to be installed.
    if (await file.exists()) {
      await file.delete();
      appLog('UPDATE', 'deleted stale cached DMG: ${file.path}');
    }

    // Releases overwrite one Drive file under a fixed id, and Drive keeps
    // serving a cached revision of that id for a while afterwards. Without a
    // unique query string a download can return the previous release.
    final fetchUrl = url.contains('drive.usercontent.google.com')
        ? '$url${url.contains('?') ? '&' : '?'}'
            '_t=${DateTime.now().millisecondsSinceEpoch}'
        : url;

    debugPrint('[Updater] downloading $fetchUrl → ${file.path}');
    appLog('UPDATE', 'download started url=$fetchUrl dest=${file.path}');

    // Use lux's own proxy port for the download — it has corporate proxy
    // credentials and handles SSL. Fall back to DIRECT if not running.
    // We intentionally do NOT read HTTP_PROXY/HTTPS_PROXY env vars because
    // on some machines they contain placeholder values (e.g. "seu_ip:porta")
    // that cause "Invalid proxy configuration" errors.
    final client = HttpClient();
    try {
      client.badCertificateCallback = (_, __, ___) => true;
      // Try lux proxy first (127.0.0.1:1090), fall back to DIRECT
      client.findProxy = (_) => 'PROXY 127.0.0.1:1090; DIRECT';

      final request = await client.getUrl(Uri.parse(fetchUrl));
      request.followRedirects = true;
      request.headers.set('Cache-Control', 'no-cache, no-store');
      request.headers.set('Pragma', 'no-cache');
      final response = await request.close().timeout(const Duration(minutes: 5));

      appLog('UPDATE', 'download response status=${response.statusCode} '
          'contentType=${response.headers.contentType} '
          'contentLength=${response.contentLength}');

      if (response.statusCode != 200) {
        await response.drain<void>();
        appLog('UPDATE', 'download failed — HTTP ${response.statusCode}');
        telem.telemetryError(
          'update-failed',
          'download HTTP ${response.statusCode} (${info.currentVersion} -> ${info.latestVersion})',
        );
        if (context.mounted) {
          _resolveUpdaterMessenger(context)?.showSnackBar(
            SnackBar(
              content: Text('Download failed — server returned ${response.statusCode}'),
              action: SnackBarAction(
                label: 'Open in browser',
                onPressed: () => launchUrl(Uri.parse(releasesPageUrl)),
              ),
            ),
          );
        }
        return;
      }

      // Ensure the temp directory exists before opening the file for writing.
      // getTemporaryDirectory() returns a path that may not exist yet on macOS.
      if (!await file.parent.exists()) {
        await file.parent.create(recursive: true);
      }

      final total = response.contentLength;
      int received = 0;
      int lastLoggedPct = -1;
      final sink = file.openWrite();

      // Use a Completer so we can detect hangs — if no bytes arrive for 60s, abort.
      final completer = Completer<void>();
      Timer? stallTimer;

      void resetStallTimer() {
        stallTimer?.cancel();
        stallTimer = Timer(const Duration(seconds: 60), () {
          if (!completer.isCompleted) {
            appLog('UPDATE', 'download stalled — no data for 60s, aborting');
            completer.completeError('Download stalled');
          }
        });
      }

      resetStallTimer(); // start the stall watchdog

      final sub = response.listen(
        (chunk) {
          sink.add(chunk);
          received += chunk.length;
          resetStallTimer(); // got data — reset the watchdog
          if (total > 0 && onProgress != null) {
            onProgress(received / total);
          }
          // Log every 10% to help diagnose future hangs
          if (total > 0) {
            final pct = (received * 100 ~/ total);
            if (pct >= lastLoggedPct + 10) {
              lastLoggedPct = pct;
              appLog('UPDATE', 'download progress $pct% ($received/${total}B)');
            }
          }
        },
        onDone: () {
          stallTimer?.cancel();
          if (!completer.isCompleted) completer.complete();
        },
        onError: (e) {
          stallTimer?.cancel();
          if (!completer.isCompleted) completer.completeError(e);
        },
        cancelOnError: true,
      );

      try {
        await completer.future;
        await sink.flush();
      } catch (e) {
        await sub.cancel();
        appLog('UPDATE', 'download stream error: $e');
        rethrow;
      } finally {
        stallTimer?.cancel();
        await sink.close();
      }
    } finally {
      client.close(force: true);
    }

    var fileSize = await file.length();
    appLog('UPDATE', 'download complete size=${fileSize}B file=${file.path}');
    debugPrint('[Updater] downloaded ${fileSize}B to ${file.path}');

    // Sanity check — reject HTML pages (< 1MB means we got an error page)
    if (fileSize < 1024 * 1024) {
      final peek = await file.openRead(0, 500).fold<List<int>>([], (a, b) => a..addAll(b));
      final text = String.fromCharCodes(peek.take(200));
      appLog('UPDATE', 'file too small (${fileSize}B) — likely HTML. Preview: ${text.substring(0, text.length.clamp(0, 100))}');
      debugPrint('[Updater] file too small, probably HTML: $text');
      if (context.mounted) {
        _resolveUpdaterMessenger(context)?.showSnackBar(
          SnackBar(
            content: Text(
              'Download failed — received ${fileSize}B (expected ~37MB). '
              'Check your internet connection.',
            ),
            action: SnackBarAction(
              label: 'Open in browser',
              onPressed: () => launchUrl(Uri.parse(releasesPageUrl)),
            ),
            duration: const Duration(seconds: 10),
          ),
        );
      }
      return;
    }

    // Verify the download against the appcast before installing anything.
    // sha256 is the authoritative integrity check. Size is only used as a
    // quick CDN-stale signal when sha256 is absent — a significantly smaller
    // file (>5%) means we got a cached older revision.
    if (info.sha256.isNotEmpty || info.size > 0) {
      onStatusChange?.call('Verifying download…');

      // Size check: only block if sha256 is absent AND the file is >5% smaller
      // than expected (CDN stale). A small size difference with a valid sha256
      // is acceptable — appcast size fields can be slightly off after re-uploads.
      if (info.sha256.isEmpty && info.size > 0) {
        final tolerance = (info.size * 0.05).toInt();
        if (fileSize < info.size - tolerance) {
          appLog('UPDATE',
              'size too small: got $fileSize, appcast says ${info.size} (>5% smaller, likely stale CDN) — retrying in 30s');
          await file.delete();
          onStatusChange?.call('Download looks stale — retrying in 30s…');
          await Future.delayed(const Duration(seconds: 30));

          final retryUrl = url.contains('drive.usercontent.google.com')
              ? '$url${url.contains('?') ? '&' : '?'}'
                  '_t=${DateTime.now().millisecondsSinceEpoch}'
              : url;
          final retryFile = File('${file.parent.path}/Lux-${info.latestVersion}-retry$ext');
          if (await retryFile.exists()) await retryFile.delete();

          onStatusChange?.call('Re-downloading…');
          final retryClient = HttpClient();
          try {
            retryClient.badCertificateCallback = (_, __, ___) => true;
            retryClient.findProxy = (_) => 'PROXY 127.0.0.1:1090; DIRECT';
            final retryRequest = await retryClient.getUrl(Uri.parse(retryUrl));
            retryRequest.followRedirects = true;
            retryRequest.headers.set('Cache-Control', 'no-cache, no-store');
            final retryResponse = await retryRequest.close().timeout(const Duration(minutes: 10));
            final retrySink = retryFile.openWrite();
            try {
              await retryResponse.pipe(retrySink);
            } finally {
              await retrySink.close();
            }
          } finally {
            retryClient.close(force: true);
          }
          final retrySize = await retryFile.length();

          if (retrySize < info.size - tolerance) {
            appLog('UPDATE', 'retry also too small: $retrySize vs ${info.size}');
            await retryFile.delete();
            if (context.mounted) {
              _reportBadDownload(context,
                  'Downloaded file is ${retrySize}B but expected ~${info.size}B. Try again in a minute.');
            }
            return;
          }
          await retryFile.rename(file.path);
          fileSize = retrySize;
          appLog('UPDATE', 'retry download succeeded size=$retrySize');
        } else {
          appLog('UPDATE', 'size check passed: got $fileSize, appcast says ${info.size}');
        }
      }

      if (info.sha256.isNotEmpty) {
        final verifiedInfo = await verifyDownloadedFileHash(
          file,
          info,
          appcastFetcher: appcastFetcher,
        );
        if (verifiedInfo == null) {
          await file.delete();
          if (context.mounted) {
            _reportBadDownload(
              context,
              'The downloaded update did not match its published checksum, so it '
              'was discarded. This usually means a cached copy of an older '
              'version was served. Try again in a minute.',
            );
          }
          return;
        }
        info = verifiedInfo;
      }
    } else {
      // A feed without a digest cannot be verified. Say so rather than implying
      // the download was checked.
      appLog('UPDATE', 'appcast carried no sha256/size — installing unverified');
    }

    if (Platform.isMacOS) {
      onStatusChange?.call('Mounting DMG…');
      // Best-effort quarantine strip: files fetched via Dart HttpClient normally
      // carry no com.apple.quarantine xattr, so never abort an update if xattr fails.
      try {
        await Process.run('xattr', ['-d', 'com.apple.quarantine', file.path]);
      } catch (e) {
        appLog('UPDATE', 'xattr quarantine strip skipped (non-fatal): $e');
      }
      appLog('UPDATE', 'mounting DMG');

      // Mount the DMG onto a private temp mountpoint instead of /Volumes.
      // Never list or `find /Volumes` — traversing /Volumes opens mounted USB
      // and external disks, triggering macOS TCC's "access files on a removable
      // volume" prompt on every update.
      // Retry up to 3 times on transient macOS EAGAIN ("Resource temporarily
      // unavailable") or diskarbitrationd contention right after download.
      final mountDir = Directory(
        '${tmp.path}/lux_dmg_mount_${DateTime.now().millisecondsSinceEpoch}',
      );
      await mountDir.create(recursive: true);
      final mountPoint = mountDir.path;

      ProcessResult? mountResult;
      Object? lastMountErr;
      for (int attempt = 1; attempt <= 3; attempt++) {
        try {
          final res = await Process.run(
            'hdiutil',
            buildMacOsDmgAttachArgs(file.path, mountPoint),
          );
          mountResult = res;
          lastMountErr = null;
          if (res.exitCode == 0) break;
          appLog('UPDATE', 'hdiutil attach attempt $attempt/3 failed (exit=${res.exitCode}): ${res.stderr}');
        } on ProcessException catch (e) {
          lastMountErr = e;
          appLog('UPDATE', 'hdiutil attach attempt $attempt/3 threw: $e');
        }
        if (attempt < 3) {
          await Future.delayed(Duration(seconds: attempt));
        }
      }
      if (lastMountErr != null || mountResult == null || mountResult.exitCode != 0) {
        try {
          await mountDir.delete();
        } catch (_) {}
        final detail = lastMountErr?.toString() ?? '${mountResult?.stderr ?? "unknown error"}';
        appLog('UPDATE', 'hdiutil attach failed after retries: $detail');
        telem.telemetryError(
          'update-failed',
          'macOS DMG mount failed (${info.latestVersion}): $detail',
        );
        if (context.mounted) {
          _resolveUpdaterMessenger(context)?.showSnackBar(
            SnackBar(content: Text('Could not mount DMG: $detail')),
          );
        }
        return;
      }

      try {
        final appPath = await findMacOsAppInMountPoint(mountPoint);
        if (appPath == null || appPath.isEmpty) {
          appLog('UPDATE', 'Lux.app not found in mounted DMG at $mountPoint');
          if (context.mounted) {
            _resolveUpdaterMessenger(context)?.showSnackBar(
              const SnackBar(content: Text('Lux.app not found in downloaded DMG')),
            );
          }
          return;
        }

        appLog('UPDATE', 'found app at $appPath — installing as user');

        // ── User-space install ──────────────────────────────────────────────
        // /Applications/Lux.app is owned by the user — no root needed to replace it.
        // We install directly from Dart in the user's GUI session, then relaunch
        // from the same session. This is the key fix for post-update relaunch on Sequoia.

        onStatusChange?.call('Installing…');

        // Kill lux_core before replacing the bundle (wrapper script would be overwritten)
        await Process.run('sudo', ['-n', 'pkill', '-9', '-f', 'lux_core_real'],
            runInShell: false);
        await Future.delayed(const Duration(seconds: 1));

        const dest = '/Applications/Lux.app';
        final destNew = '$dest.new';

        // Atomic install: ditto to .new, then mv (with sudo fallback for SIP-enabled Macs)
        await Process.run('sudo', ['-n', 'rm', '-rf', destNew]);
        await Process.run('rm', ['-rf', destNew]); // also try without sudo
        final dittoResult = await Process.run('ditto', [appPath, destNew]);
        if (dittoResult.exitCode != 0) {
          appLog('UPDATE', 'ditto failed: ${dittoResult.stderr}');
          telem.telemetryError(
            'update-failed',
            'macOS ditto install failed (${info.latestVersion}): ${dittoResult.stderr}',
          );
          if (context.mounted) {
            _resolveUpdaterMessenger(context)?.showSnackBar(
              SnackBar(content: Text('Install failed: ${dittoResult.stderr}')),
            );
          }
          return;
        }

        await Process.run('sudo', ['-n', 'rm', '-rf', dest]);
        final mvResult = await Process.run('sudo', ['-n', 'mv', destNew, dest]);
        if (mvResult.exitCode != 0) {
          // sudo mv failed — try without sudo (SIP disabled or user-owned)
          await Process.run('rm', ['-rf', dest]);
          await Process.run('mv', [destNew, dest]);
        }
        appLog('UPDATE', 'app installed to $dest');
      } finally {
        await Process.run('hdiutil', ['detach', mountPoint, '-quiet', '-force']);
        try {
          if (await mountDir.exists()) await mountDir.delete();
        } catch (_) {}
      }

      // ── Elevation setup (root needed via OS admin prompt) ──────────────────
      // Write a unique temp script and invoke via osascript with administrator
      // privileges instead of relying on a user-writable lux_updater.sh sudoers rule.
      final elevTempDir = Directory.systemTemp.createTempSync('lux_upd_elev_');
      final elevScript = File('${elevTempDir.path}/lux_elevate.sh');
      final elevScriptContent = _buildElevationScript();
      try {
        await elevScript.writeAsString(elevScriptContent);
        await Process.run('chmod', ['+x', elevScript.path]);
        final shellQuotedPath =
            "'${elevScript.path.replaceAll("'", r"'\''")}'";
        final escapedShellCommand = 'bash $shellQuotedPath'
            .replaceAll(r'\', r'\\')
            .replaceAll('"', r'\"');
        final appleScript =
            'do shell script "$escapedShellCommand" with prompt "Lux needs administrator privileges to finish updating." with administrator privileges';
        appLog('UPDATE', 'running post-update elevation script via osascript');
        final elevRes = await Process.run(
          '/usr/bin/osascript',
          ['-e', appleScript],
          runInShell: false,
        );
        appLog('UPDATE', 'elevation setup exited ${elevRes.exitCode}');
      } catch (e) {
        appLog('UPDATE', 'elevation setup failed (non-fatal): $e');
        // Non-fatal — lux_core will prompt for elevation on next start
      } finally {
        try {
          if (await elevTempDir.exists()) {
            await elevTempDir.delete(recursive: true);
          }
        } catch (_) {}
      }

      // ── Relaunch from user GUI session ────────────────────────────────────
      // We are still running as the user in the GUI session — open works here.
      // Kill the current process first so open actually launches a new instance.
      onStatusChange?.call('Restarting Lux…');
      appLog('UPDATE', 'relaunching Lux from user session');
      // Use a detached shell script that waits for THIS process to die before opening
      final myPid = pid; // current Dart process PID
      final relaunchScript = File('/tmp/lux_reopen.sh');
      await relaunchScript.writeAsString(
        '#!/bin/bash\n'
        '# Wait for this Dart process ($myPid) to exit\n'
        'for i in \$(seq 1 20); do\n'
        '  kill -0 $myPid 2>/dev/null || break\n'
        '  sleep 0.5\n'
        'done\n'
        '# Kill ALL remaining Lux app processes owned by this user — prevents double-instance after update.\n'
        '# The macOS app shell can linger briefly after the Dart process exits.\n'
        'pkill -u "\$(id -u)" -x Lux 2>/dev/null || true\n'
        'sudo -n pkill -9 -f lux_core_real 2>/dev/null || true\n'
        '# Wait for all Lux processes owned by this user to fully die before opening new instance\n'
        'for i in \$(seq 1 20); do\n'
        '  pgrep -u "\$(id -u)" -x Lux > /dev/null 2>&1 || break\n'
        '  sleep 0.3\n'
        'done\n'
        'sleep 0.5\n'
        '/usr/bin/open -a /Applications/Lux.app\n'
        'rm -f /tmp/lux_reopen.sh\n',
      );
      await Process.run('chmod', ['+x', relaunchScript.path]);
      // Mark this as a post-update relaunch so the relaunched app's shared-
      // computer flow never mistakes it for an OS login and logs the user out.
      await writePostUpdateRelaunchAt();
      await Process.start('bash', [relaunchScript.path],
          mode: ProcessStartMode.detached);
      await Future.delayed(const Duration(milliseconds: 300));
      // Record that we just updated so the relaunched app doesn't prompt again
      telem.telemetryOp(
        'update-install',
        'macOS ${info.currentVersion} -> ${info.latestVersion} (${info.channel})',
      );
      await telem
          .flushTelemetry(stopTimer: true)
          .timeout(const Duration(seconds: 3), onTimeout: () {});
      await writeLastUpdateCheckAt();
      exit(0);
    } else if (Platform.isWindows) {
      onStatusChange?.call('Installing…');
      // Same pattern as macOS: write a standalone updater script, launch it
      // detached so it outlives this process, then exit lux.
      // The script waits for lux to fully die, then runs the installer.
      appLog('UPDATE', 'writing detached Windows updater script');

      final scriptPath = '${file.parent.path}\\lux_updater.bat';
      final script = buildWindowsUpdaterScript(file.path);
      await File(scriptPath).writeAsString(script);

      // Launch the bat via a VBScript shim. This is the ONLY Windows mechanism
      // that reliably runs a process with NO visible window:
      //   WScript.Shell.Run(cmd, 0, False)  — 0 = SW_HIDE, False = don't wait.
      // Both `cmd /c start /b` and `powershell Start-Process -WindowStyle Hidden`
      // leave a console window flashing/open for the whole update (the console
      // is allocated before the style hint is honored). The VBS shim never
      // allocates a visible console at all.
      final vbsPath = '${file.parent.path}\\lux_updater.vbs';
      // Escape the bat path for a VBS double-quoted string (double the quotes).
      final batForVbs = scriptPath.replaceAll('"', '""');
      final vbs =
          'Set s = CreateObject("WScript.Shell")\r\n'
          's.Run "cmd /c ""$batForVbs""", 0, False\r\n';
      await File(vbsPath).writeAsString(vbs);

      appLog('UPDATE', 'launching hidden updater via VBS shim and exiting');

      // Mark this as a post-update relaunch so the relaunched app's shared-
      // computer flow never mistakes it for an OS login and logs the user out.
      await writePostUpdateRelaunchAt();

      await Process.start(
        'wscript.exe',
        [vbsPath],
        mode: ProcessStartMode.detached,
        runInShell: false,
      );

      // Give script a moment to start, then exit
      await Future.delayed(const Duration(milliseconds: 500));
      appLog('UPDATE', 'exiting lux for updater');
      // Record that we just updated so the relaunched app doesn't prompt again
      telem.telemetryOp(
        'update-install',
        'Windows ${info.currentVersion} -> ${info.latestVersion} (${info.channel})',
      );
      await telem
          .flushTelemetry(stopTimer: true)
          .timeout(const Duration(seconds: 3), onTimeout: () {});
      await writeLastUpdateCheckAt();
      exit(0);
    }
  } catch (e) {
    appLog('UPDATE', 'download error: $e');
    telem.telemetryError(
      'update-failed',
      'update exception (${info.currentVersion} -> ${info.latestVersion}): $e',
    );
    debugPrint('[Updater] download failed: $e');
    if (context.mounted) {
      _resolveUpdaterMessenger(context)?.showSnackBar(
        SnackBar(
          content: Text('Update failed: $e'),
          action: SnackBarAction(
            label: 'Open in browser',
            onPressed: () => launchUrl(Uri.parse(releasesPageUrl)),
          ),
          duration: const Duration(seconds: 10),
        ),
      );
    }
  }
}

// ── Windows updater script ────────────────────────────────────────────────────

/// Determines the Inno Setup scope flag (`/ALLUSERS` vs `/CURRENTUSER`) for an
/// in-app Windows update based on where Lux is currently installed.
///
/// - Under `Program Files` or `Program Files (x86)` → `'/ALLUSERS'` so an Admin
///   update replaces the single shared copy for every user and never creates a
///   duplicate copy in Admin's `%LOCALAPPDATA%\Programs\lux`.
/// - Under `AppData\Local` → `'/CURRENTUSER'`.
/// - Otherwise returns `null`.
String? resolveWindowsInstallerScopeFlag(
  String executableOrDirPath, {
  Map<String, String>? environment,
}) {
  String norm(String raw) {
    var s = raw.trim().replaceAll('/', '\\').toLowerCase();
    while (s.length > 3 && s.endsWith('\\')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  final p = norm(executableOrDirPath);
  final env = environment ?? Platform.environment;
  final pf = env['ProgramFiles'] ?? env['PROGRAMFILES'] ?? '';
  final pf86 = env['ProgramFiles(x86)'] ?? env['PROGRAMFILES(X86)'] ?? '';
  final normPf = pf.trim().isNotEmpty ? norm(pf) : '';
  final normPf86 = pf86.trim().isNotEmpty ? norm(pf86) : '';

  final inProgramFiles = p.contains(r'\program files\') ||
      p.endsWith(r'\program files') ||
      p.contains(r'\program files (x86)\') ||
      p.endsWith(r'\program files (x86)') ||
      (normPf.isNotEmpty && (p == normPf || p.startsWith('$normPf\\'))) ||
      (normPf86.isNotEmpty && (p == normPf86 || p.startsWith('$normPf86\\')));
  if (inProgramFiles) {
    return '/ALLUSERS';
  }
  if (p.contains(r'\appdata\local\') || p.endsWith(r'\appdata\local')) {
    return '/CURRENTUSER';
  }
  return null;
}

/// Builds a standalone Windows batch file that runs OUTSIDE the Lux process.
/// Flow: Lux writes script → launches detached → Lux exits →
///       script waits → stops lux_core → runs installer elevated (UAC) →
///       installer's ssPostInstall does schtasks /run to relaunch Lux.
@visibleForTesting
String buildWindowsUpdaterScript(
  String installerPath, {
  String? installDir,
  String? executablePath,
  Map<String, String>? environment,
}) {
  // Escape backslashes for the batch file
  final escaped = installerPath.replaceAll('/', '\\');
  // Single-quoted for PowerShell inside batch (avoids double-quote nesting issues)
  final psEscaped = escaped.replaceAll("'", "''");

  final resolvedExe = executablePath ?? Platform.resolvedExecutable;
  // Determine current installation directory from running process if not provided
  final targetDir = (installDir ?? File(resolvedExe).parent.path)
      .replaceAll('/', '\\');
  final psTargetDir = targetDir.replaceAll("'", "''");
  final scopeFlag = resolveWindowsInstallerScopeFlag(
    executablePath ?? targetDir,
    environment: environment,
  );
  final scopeArgPrefix = scopeFlag != null ? "'$scopeFlag'," : '';

  return '@echo off\r\n'
      'echo Lux updater started at %date% %time% > "%TEMP%\\lux_updater.log"\r\n'
      '\r\n'
      ':: Verify installer exists and is not empty before doing anything\r\n'
      'if not exist "$escaped" (\r\n'
      '    echo ERROR: installer not found: $escaped >> "%TEMP%\\lux_updater.log"\r\n'
      '    exit /b 1\r\n'
      ')\r\n'
      'for %%A in ("$escaped") do if %%~zA LSS 1000000 (\r\n'
      '    echo ERROR: installer too small [%%~zA bytes] - likely corrupt >> "%TEMP%\\lux_updater.log"\r\n'
      '    exit /b 1\r\n'
      ')\r\n'
      '\r\n'
      ':: Step 1: Stop LuxCoreService and scheduled tasks so nothing auto-respawns\r\n'
      'sc stop LuxCoreService >nul 2>&1\r\n'
      'schtasks /end /tn LuxApp >nul 2>&1\r\n'
      'schtasks /end /tn LuxCore >nul 2>&1\r\n'
      'schtasks /end /tn LuxInstall >nul 2>&1\r\n'
      'schtasks /end /tn TestLuxApp >nul 2>&1\r\n'
      '\r\n'
      ':: Step 2: Kill lux.exe and launchers FIRST — watchdog inside lux.exe restarts lux_core if killed first!\r\n'
      'taskkill /F /IM lux.exe /T >nul 2>&1\r\n'
      'taskkill /F /IM lux_launcher.exe /T >nul 2>&1\r\n'
      'taskkill /F /IM admin_lux.exe /T >nul 2>&1\r\n'
      'taskkill /F /IM admin_lux_tray.exe /T >nul 2>&1\r\n'
      'taskkill /F /IM admin_lux_tray_handler.exe /T >nul 2>&1\r\n'
      '\r\n'
      ':: Step 3: Kill lux_core and dialog helpers\r\n'
      'taskkill /F /IM lux_core.exe /T >nul 2>&1\r\n'
      'taskkill /F /IM lux_core_arm64.exe /T >nul 2>&1\r\n'
      'taskkill /F /IM lux-dialog.exe /T >nul 2>&1\r\n'
      'taskkill /F /IM lux-dialog-slim.exe /T >nul 2>&1\r\n'
      '\r\n'
      ':: Step 4: Aggressive PowerShell process termination (Stop-Process + CIM/WMI)\r\n'
      'powershell -NoProfile -NonInteractive -Command "Stop-Process -Name lux,lux_core,lux_launcher,admin_lux,admin_lux_tray,admin_lux_tray_handler,lux-dialog,lux-dialog-slim -Force -ErrorAction SilentlyContinue; Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { \$_.Name -match \'^(lux|lux_core|lux_core_arm64|lux_launcher|admin_lux|admin_lux_tray|admin_lux_tray_handler|lux-dialog|lux-dialog-slim)\\.exe\$\' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }" >nul 2>&1\r\n'
      '\r\n'
      ':: Step 5: Bounded verification loop (wait up to 3 seconds)\r\n'
      'set /a _wait_count=0\r\n'
      ':wait_procs\r\n'
      'ping 127.0.0.1 -n 2 >nul\r\n'
      'tasklist /FI "IMAGENAME eq lux_core.exe" 2>nul | find /i "lux_core.exe" >nul\r\n'
      'if not errorlevel 1 (\r\n'
      '    taskkill /F /IM lux_core.exe /T >nul 2>&1\r\n'
      '    set /a _wait_count+=1\r\n'
      '    if %_wait_count% LSS 6 goto wait_procs\r\n'
      ')\r\n'
      'echo processes killed >> "%TEMP%\\lux_updater.log"\r\n'
      '\r\n'
      ':: Step 6: Rename locked binaries out of the way if still held by OS handle\r\n'
      'set "_bin_dir=$targetDir"\r\n'
      'set "_core_bin=%_bin_dir%\\data\\flutter_assets\\assets\\bin\\lux_core.exe"\r\n'
      'if exist "%_core_bin%" (\r\n'
      '    del /f /q "%_core_bin%.old" >nul 2>&1\r\n'
      '    ren "%_core_bin%" "lux_core.exe.old" >nul 2>&1\r\n'
      ')\r\n'
      'if exist "%_bin_dir%\\lux.exe" (\r\n'
      '    del /f /q "%_bin_dir%\\lux.exe.old" >nul 2>&1\r\n'
      '    ren "%_bin_dir%\\lux.exe" "lux.exe.old" >nul 2>&1\r\n'
      ')\r\n'
      '\r\n'
      ':: Step 7: Run installer elevated via PowerShell Start-Process -Verb RunAs\r\n'
      'echo Running installer: $escaped >> "%TEMP%\\lux_updater.log"\r\n'
      'powershell -NonInteractive -WindowStyle Hidden -Command '
      '"\$p = Start-Process -FilePath \'$psEscaped\' '
      '-ArgumentList $scopeArgPrefix\'/VERYSILENT\',\'/SUPPRESSMSGBOXES\',\'/NORESTART\',\\"/DIR=$psTargetDir\\",\\"/LOG=\$env:TEMP\\lux_setup.log\\" '
      '-Verb RunAs -Wait -PassThru; exit \$p.ExitCode"\r\n'
      'echo Installer exited with code %errorlevel% >> "%TEMP%\\lux_updater.log"\r\n'
      '\r\n'
      ':: Step 8: Clean up old renamed binaries\r\n'
      'if exist "%_core_bin%.old" del /f /q "%_core_bin%.old" >nul 2>&1\r\n'
      'if exist "%_bin_dir%\\lux.exe.old" del /f /q "%_bin_dir%\\lux.exe.old" >nul 2>&1\r\n'
      '\r\n'
      ':: Step 9: Launch Lux explicitly in the user session\r\n'
      'echo Launching Lux in user session >> "%TEMP%\\lux_updater.log"\r\n'
      'start "" "$targetDir\\lux.exe"\r\n'
      '\r\n'
      ':: Clean up the VBS shim and this script\r\n'
      'del "%~dp0lux_updater.vbs" >nul 2>&1\r\n'
      'del "%~f0"\r\n';
}

// ── macOS install helpers ──────────────────────────────────────────────────────

/// Builds a minimal elevation-only script that sets up lux_core_real with
/// setuid root + NOPASSWD sudoers. No install, no relaunch — just elevation.
/// The install itself is now done in-process by Flutter as the user.
String _buildElevationScript() {
  final sudoersBody = buildSudoersContent(canonicalRealCorePath).trimRight();
  return '''#!/bin/bash
exec >> /tmp/lux_elevation.log 2>&1
echo "Elevation setup started at \$(date)"

DEST="/Applications/Lux.app"
BIN="\$DEST/Contents/Frameworks/App.framework/Resources/flutter_assets/assets/bin/lux_core"
REAL="\${BIN}_real"
HELPER_DIR="/Library/PrivilegedHelperTools/com.github.igoogolx.lux"
USER_NAME=\$(stat -f '%Su' /dev/console 2>/dev/null || echo "\$SUDO_USER")

# Clear quarantine first — without this, mv/chmod fail on downloaded apps.
xattr -cr "\$DEST" 2>/dev/null || true

# After an update, lux_core is a fresh binary (not the wrapper script).
# _real may still exist from the previous install. Handle all states:
#   A) lux_core is wrapper, _real is binary — already set up, just fix perms
#   B) lux_core is binary, _real exists (old) — replace _real, create wrapper
#   C) lux_core is binary, _real absent — fresh install, move + create wrapper
if grep -q "exec sudo" "\$BIN" 2>/dev/null; then
  echo "State A: wrapper already in place"
else
  echo "State B/C: lux_core is a binary, setting up wrapper"
  # Remove stale _real if it exists (from previous version)
  rm -f "\$REAL"
  mv "\$BIN" "\$REAL"
  printf '#!/bin/bash\\nexec sudo "%s" "\\\$@"\\n' "\$REAL" > "\$BIN"
  chmod 755 "\$BIN"
fi

# Give /Applications/Lux.app back to the user so future updates don't need sudo.
# Restore root:wheel ownership on BOTH lux_core wrapper and lux_core_real immediately after.
chown -R "\$USER_NAME":staff "\$DEST" 2>/dev/null || true
if [ -f "\$BIN" ]; then
  chown root:wheel "\$BIN" 2>/dev/null || true
  chmod 755 "\$BIN" 2>/dev/null || true
fi
if [ -f "\$REAL" ]; then
  chown root:wheel "\$REAL" 2>/dev/null || true
  chmod 4755 "\$REAL" 2>/dev/null || true
fi

# Ensure helper dir is root-owned (never user-writable)
mkdir -p "\$HELPER_DIR"
chown root:wheel "\$HELPER_DIR" 2>/dev/null || true
chmod 755 "\$HELPER_DIR" 2>/dev/null || true

# Update sudoers with %staff rule pinned ONLY to canonical lux_core_real
if [ -f "\$REAL" ]; then
  cat > /etc/sudoers.d/lux_core << 'SUDOERS'
$sudoersBody
SUDOERS
  chown root:wheel /etc/sudoers.d/lux_core
  chmod 0440 /etc/sudoers.d/lux_core
  if ! visudo -c -f /etc/sudoers.d/lux_core 2>/dev/null; then
    echo "ERROR: sudoers validation failed, removing entry"
    rm -f /etc/sudoers.d/lux_core
  fi
fi

echo "Elevation setup complete at \$(date)"
''';
}

