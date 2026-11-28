import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/theme.dart';

/// Hidden developer lab dialog for the undercover LuxWig SWG engine.
///
/// Never linked from navigation, menus, or settings search — opened exclusively
/// by tapping the version tile 7 times within 4 seconds.
Future<void> showLuxWigEasterEggDialog(
  BuildContext context,
  CoreManager coreManager,
) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _LuxWigLabDialog(coreManager: coreManager),
  );
}

class _LuxWigLabDialog extends StatefulWidget {
  final CoreManager coreManager;
  const _LuxWigLabDialog({required this.coreManager});

  @override
  State<_LuxWigLabDialog> createState() => _LuxWigLabDialogState();
}

class _LuxWigLabDialogState extends State<_LuxWigLabDialog> {
  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _flash;

  bool _enabled = false;
  bool _locked = false;
  int _tenantRuleCount = 0;
  int _dlpRuleCount = 0;
  int _auditBuffered = 0;
  int _auditSent = 0;
  String _lastSync = '';
  List<Map<String, dynamic>> _events = const [];

  final _policyUrlCtrl = TextEditingController();
  final _policySecretCtrl = TextEditingController();
  final _pinCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _policyUrlCtrl.dispose();
    _policySecretCtrl.dispose();
    _pinCtrl.dispose();
    super.dispose();
  }

  Options _pinOptions() {
    final pin = _pinCtrl.text.trim();
    if (pin.isEmpty) return Options();
    return Options(headers: {'X-LuxWig-Pin': pin});
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final statusRes = await widget.coreManager.dio.get('/luxwig/status');
      final cfgRes = await widget.coreManager.dio.get('/luxwig/config');
      final auditRes = await widget.coreManager.dio
          .get('/luxwig/audit/recent', queryParameters: {'limit': 20});

      final st = statusRes.data is Map ? statusRes.data as Map : const {};
      final cfg = cfgRes.data is Map ? cfgRes.data as Map : const {};
      final policySync =
          cfg['policySync'] is Map ? cfg['policySync'] as Map : const {};
      final audit = auditRes.data is Map ? auditRes.data as Map : const {};
      final rawEvents = audit['events'] is List ? audit['events'] as List : [];

      if (!mounted) return;
      setState(() {
        _enabled = st['enabled'] == true;
        _locked = st['locked'] == true;
        _tenantRuleCount = (st['tenantRuleCount'] as num?)?.toInt() ?? 0;
        _dlpRuleCount = (st['dlpRuleCount'] as num?)?.toInt() ?? 0;
        _auditBuffered = (st['auditBuffered'] as num?)?.toInt() ?? 0;
        _auditSent = (st['auditSent'] as num?)?.toInt() ?? 0;
        _lastSync = (st['lastPolicySync'] ?? '').toString();
        _policyUrlCtrl.text = (policySync['url'] ?? '').toString();
        _events = rawEvents
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Failed to reach /luxwig: $e';
        _loading = false;
      });
    }
  }

  Future<void> _runAction(Future<void> Function() fn, String okMsg) async {
    setState(() {
      _busy = true;
      _error = null;
      _flash = null;
    });
    try {
      await fn();
      if (!mounted) return;
      _flash = okMsg;
      await _refresh();
    } on DioException catch (e) {
      final data = e.response?.data;
      final msg = (data is Map && (data['message'] ?? data['error']) != null)
          ? (data['message'] ?? data['error']).toString()
          : e.message ?? '$e';
      if (!mounted) return;
      setState(() => _error = msg);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleEnabled(bool value) => _runAction(
        () => widget.coreManager.dio.post(
          '/luxwig/config',
          data: {'enabled': value},
          options: _pinOptions(),
        ),
        value ? 'LuxWig engine enabled' : 'LuxWig engine disabled',
      );

  Future<void> _addSampleDlpRule() => _runAction(
        () => widget.coreManager.dio.post(
          '/luxwig/config',
          data: {
            'enabled': true,
            'dlpRules': [
              {
                'id': 'lab-sample-dlp',
                'name': 'Lab Confidential Token Block',
                'directions': ['request', 'ws_client'],
                'patterns': ['LUXWIG-SECRET-TEST'],
                'action': 'block',
                'message': 'Blocked by LuxWig Lab DLP test rule',
                'enabled': true,
              }
            ],
          },
          options: _pinOptions(),
        ),
        'Enabled LuxWig + sample DLP block rule (pattern: LUXWIG-SECRET-TEST)',
      );

  Future<void> _addYouTubeModeratePreset() => _runAction(
        () => widget.coreManager.dio.post(
          '/luxwig/config',
          data: {
            'enabled': true,
            'tenantRules': [
              {
                'id': 'lab-youtube-moderate',
                'hostSuffixes': ['youtube.com', 'm.youtube.com'],
                'addHeaders': {'YouTube-Restrict': 'Moderate'},
                'enabled': true,
              }
            ],
          },
          options: _pinOptions(),
        ),
        'Enabled LuxWig + YouTube Moderate tenant header rule',
      );

  Future<void> _syncPolicy() => _runAction(
        () async {
          final url = _policyUrlCtrl.text.trim();
          if (url.isNotEmpty) {
            await widget.coreManager.dio.post(
              '/luxwig/config',
              data: {
                'policySync': {
                  'url': url,
                  if (_policySecretCtrl.text.trim().isNotEmpty)
                    'hmacSecret': _policySecretCtrl.text.trim(),
                },
              },
              options: _pinOptions(),
            );
          }
          await widget.coreManager.dio.post('/luxwig/policy/sync');
        },
        'Policy sync completed',
      );

  Future<void> _toggleLock() => _runAction(
        () async {
          final pin = _pinCtrl.text.trim();
          if (_locked) {
            await widget.coreManager.dio
                .post('/luxwig/unlock', data: {'pin': pin});
          } else {
            await widget.coreManager.dio
                .post('/luxwig/lock', data: {'pin': pin});
          }
        },
        _locked ? 'LuxWig unlocked' : 'LuxWig tamper-locked',
      );

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<LuxTokens>() ?? LuxTokens.dark;
    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.science_outlined, size: 18, color: tokens.cobalt),
          const SizedBox(width: 8),
          const Text('LuxWig Undercover Lab', style: TextStyle(fontSize: 15)),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: _enabled
                  ? tokens.cobalt.withValues(alpha: 0.16)
                  : tokens.subtlePillBg,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              _enabled ? 'ACTIVE' : 'DORMANT',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: _enabled ? tokens.cobalt : tokens.textMuted,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 520,
        child: _loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              )
            : SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Hidden endpoint-SWG test engine. Off by default and invisible in normal UI. Enable HTTPS MITM in Advanced Settings to test HTTPS headers/DLP/WebSockets.',
                      style: TextStyle(fontSize: 11.5, color: tokens.textMuted),
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 8),
                      Text(_error!,
                          style:
                              TextStyle(fontSize: 11.5, color: tokens.danger)),
                    ],
                    if (_flash != null) ...[
                      const SizedBox(height: 8),
                      Text(_flash!,
                          style:
                              TextStyle(fontSize: 11.5, color: tokens.emerald)),
                    ],
                    const SizedBox(height: 12),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Enable Undercover LuxWig Engine',
                          style: TextStyle(fontSize: 13)),
                      subtitle: Text(
                        'Tenant rules: $_tenantRuleCount · DLP rules: $_dlpRuleCount · Audit buffered: $_auditBuffered (sent: $_auditSent)',
                        style: TextStyle(fontSize: 11, color: tokens.textMuted),
                      ),
                      value: _enabled,
                      onChanged: _busy ? null : _toggleEnabled,
                    ),
                    const Divider(),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: _busy ? null : _addSampleDlpRule,
                          child: const Text('Load Test DLP Rule',
                              style: TextStyle(fontSize: 11.5)),
                        ),
                        OutlinedButton(
                          onPressed: _busy ? null : _addYouTubeModeratePreset,
                          child: const Text('Load YouTube Tenant Preset',
                              style: TextStyle(fontSize: 11.5)),
                        ),
                        OutlinedButton(
                          onPressed: _busy ? null : _refresh,
                          child: const Text('Refresh',
                              style: TextStyle(fontSize: 11.5)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text('Remote Signed Policy Sync',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: tokens.textPrimary)),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _policyUrlCtrl,
                            decoration: const InputDecoration(
                              isDense: true,
                              hintText: 'https://policy.internal/luxwig.json',
                              border: OutlineInputBorder(),
                            ),
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: _busy ? null : _syncPolicy,
                          child: const Text('Sync',
                              style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                    if (_lastSync.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text('Last sync: $_lastSync',
                          style:
                              TextStyle(fontSize: 11, color: tokens.textMuted)),
                    ],
                    const SizedBox(height: 12),
                    Text('Tamper Lock (Admin PIN)',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: tokens.textPrimary)),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _pinCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              isDense: true,
                              hintText: 'Admin PIN (required to lock/unlock)',
                              border: OutlineInputBorder(),
                            ),
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: _busy ? null : _toggleLock,
                          child: Text(_locked ? 'Unlock' : 'Lock',
                              style: const TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                    if (_events.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text('Recent Audit Events (${_events.length})',
                          style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: tokens.textPrimary)),
                      const SizedBox(height: 4),
                      for (final ev in _events.take(8))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: Text(
                            '${ev['kind'] ?? ''} · ${ev['host'] ?? ''} · ${ev['action'] ?? ''} (${ev['detail'] ?? ''})',
                            style: TextStyle(
                                fontSize: 11, color: tokens.textMuted),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                  ],
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
