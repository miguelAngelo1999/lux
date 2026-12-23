import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:lux/widget/pac_rules_dialog.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/core/core_config.dart';

/// Thrown by a reconnect/validation step when the freshly-saved credentials
/// fail to authenticate through the proxy. Carries no raw server body, so the
/// dialog shows a clean "wrong password" message instead of an HTML 500 page.
class ReauthFailed implements Exception {
  const ReauthFailed();
}

/// Thrown by a reconnect/validation step when the proxy or PAC URL cannot be
/// reached on the current network (as opposed to an HTTP 407 wrong password).
class ReauthUnreachable implements Exception {
  final String detail;
  const ReauthUnreachable([this.detail = '']);
}

/// Dialog for creating or editing a proxy configuration.
/// Supports HTTP, SOCKS5, and Shadowsocks proxy types.
///
/// Password model (per product requirements):
///  - A NEW password (creating a proxy, or retyping an existing one) is the
///    user's own fresh input, so it is freely revealable while typing — no
///    admin auth needed.
///  - Once a password is SAVED, it is not editable. The field shows a locked
///    placeholder and a "Retype password" button. The stored password is never
///    shown back.
///  - Pressing "Retype password" clears the field and re-enters typing mode,
///    freely revealable again.
///  - Pressing Enter in the password field saves and closes the dialog.
class ProxyEditDialog extends StatefulWidget {
  final CoreManager coreManager;
  final ProxyDetail? initialValue; // null = create new
  final VoidCallback onSaved;

  /// When true the dialog opens focused on the password field and shows a
  /// banner explaining the current password no longer authenticates. Used by
  /// the credential-expiry flow.
  final bool focusPasswordForReauth;

  /// When true, start with an EMPTY username field instead of pre-filling the
  /// previous user's username. Used by the shared/community-computer startup
  /// flow so a new person signs in fresh rather than inheriting the prior
  /// user's username. Defaults to false so the normal re-auth flow keeps the
  /// existing username.
  final bool clearUsernameForReauth;

  /// Optional action run AFTER the proxy is saved but BEFORE the dialog closes
  /// (used by the credential-expiry flow to restart the core with the new
  /// credentials). If it throws, the dialog stays open with an error so the
  /// user can correct the password and retry — instead of closing and giving
  /// up. Awaited inside _save().
  final Future<void> Function()? reconnectAfterSave;

  /// When true (restricted standard users on a shared/community PC), the dialog
  /// displays a read-only proxy summary (name + host:port) and ONLY Username +
  /// Password inputs with Save/Cancel — hiding server, port, type, name, PAC,
  /// password mode, and lock controls.
  final bool credentialsOnly;

  const ProxyEditDialog({
    super.key,
    required this.coreManager,
    this.initialValue,
    required this.onSaved,
    this.focusPasswordForReauth = false,
    this.clearUsernameForReauth = false,
    this.reconnectAfterSave,
    this.credentialsOnly = false,
  });

  @override
  State<ProxyEditDialog> createState() => _ProxyEditDialogState();
}

class _ProxyEditDialogState extends State<ProxyEditDialog> {
  final _formKey = GlobalKey<FormState>();
  final _passwordCtrl = TextEditingController();
  final _passwordFocus = FocusNode();
  final _pacCtrl = TextEditingController();
  final _serverCtrl = TextEditingController();

  late String _name;
  late String _server;
  late int _port;
  late String _username;
  late String _type;
  late String _passwordMode;
  late int _passwordTTLMinutes;
  late String _pacUrl;

  bool _isLoading = false;
  bool _obscurePassword = true;

  // Whether the user is entering a fresh password right now. New proxy = always
  // true. Existing proxy = false until the user hits "Retype password".
  bool _retyping = false;
  // Whether the existing (edited) proxy already has a stored password.
  bool _hasStoredPassword = false;

  bool get isEditing => widget.initialValue != null;

  @override
  void initState() {
    super.initState();
    final iv = widget.initialValue;
    _name = iv?.name ?? '';
    _server = iv?.server ?? '';
    _port = iv?.port ?? 1080;
    _username = widget.clearUsernameForReauth
        ? ''
        : (iv?.raw['username'] as String? ?? '');
    _type = iv?.type ?? 'http';
    _passwordMode = iv?.raw['passwordMode'] as String? ?? 'persistent';
    _passwordTTLMinutes = (iv?.raw['passwordTTLMinutes'] as num?)?.toInt() ?? 60;
    _pacUrl = iv?.raw['pacUrl'] as String? ?? '';
    _pacCtrl.text = _pacUrl;
    _serverCtrl.text = _server;

    _hasStoredPassword = isEditing && (iv?.password ?? '').isNotEmpty;
    // New proxy → typing from the start. Existing proxy with a stored password
    // → locked until the user chooses to retype. Existing proxy WITHOUT a
    // stored password → typing from the start.
    _retyping = !_hasStoredPassword;

    // Re-auth flow: force retype mode and focus the password field.
    if (widget.focusPasswordForReauth) {
      _retyping = true;
      _passwordCtrl.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _passwordFocus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _passwordCtrl.dispose();
    _passwordFocus.dispose();
    _pacCtrl.dispose();
    _serverCtrl.dispose();
    super.dispose();
  }

  /// True when this is a PAC-only proxy: the user supplied a PAC URL and left
  /// the Server blank. The PAC then supplies the upstream address per
  /// connection, so Server/Port are not required.
  bool get _isPacOnly =>
      _pacCtrl.text.trim().isNotEmpty && _serverCtrl.text.trim().isEmpty;

  /// Begin retyping the password from scratch: clear the field, enter typing
  /// mode (freely revealable), and focus it.
  void _startRetype() {
    setState(() {
      _retyping = true;
      _obscurePassword = true;
      _passwordCtrl.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _passwordFocus.requestFocus();
    });
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    _formKey.currentState!.save();

    setState(() => _isLoading = true);

    try {
      final Map<String, dynamic> proxyData;
      if (widget.credentialsOnly && isEditing) {
        // Restricted mode: preserve every existing field untouched and only
        // update username + password.
        proxyData = Map<String, dynamic>.from(widget.initialValue!.raw);
        proxyData['username'] = _username.trim();
        if (_retyping) {
          proxyData['password'] = _passwordCtrl.text;
          if (_passwordCtrl.text.isNotEmpty) {
            proxyData.remove('passwordLocked');
          }
        }
        proxyData['id'] = widget.initialValue!.id;
        await widget.coreManager.updateProxy(widget.initialValue!.id, proxyData);
      } else {
        final normalizedPac = normalizePacUrl(_pacUrl);
        proxyData = <String, dynamic>{
          'name': _name.trim(),
          'server': _server.trim(),
          'port': _port,
          'username': _username.trim(),
          'type': _type,
          'passwordMode': _passwordMode,
          if (normalizedPac.isNotEmpty) 'pacUrl': normalizedPac,
        };

        // Only send the password when the user actually typed a new one. If they
        // left an existing proxy's password untouched (not retyping), omit it so
        // the stored value is preserved.
        if (_retyping) {
          proxyData['password'] = _passwordCtrl.text;
        } else if (isEditing) {
          proxyData['password'] = widget.initialValue!.password ?? '';
        } else {
          proxyData['password'] = '';
        }

        if (_passwordMode == 'timed') {
          proxyData['passwordTTLMinutes'] = _passwordTTLMinutes;
        }

        if (isEditing) {
          proxyData['id'] = widget.initialValue!.id;
          await widget.coreManager
              .updateProxy(widget.initialValue!.id, proxyData);
        } else {
          await widget.coreManager.addProxy(proxyData);
        }
      }

      // Reconnect (restart the core) BEFORE closing, so a failure keeps the
      // dialog open for a retry instead of closing and giving up. Only the
      // credential-expiry flow passes this; other callers close immediately.
      if (widget.reconnectAfterSave != null) {
        await widget.reconnectAfterSave!();
      }

      if (mounted) {
        widget.onSaved();
        Navigator.of(context).pop();
      }
    } catch (e) {
      // Keep the dialog OPEN on failure. Re-enter typing mode and focus the
      // password so the user can immediately correct it — the whole point of
      // the credential-expiry flow. Show a short, human message, never the raw
      // HTML error body a proxy/core 500 returns.
      if (mounted) {
        setState(() {
          _retyping = true;
          _obscurePassword = true;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _passwordFocus.requestFocus();
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_friendlyError(e)),
            backgroundColor: Colors.red.shade700,
            duration: const Duration(seconds: 6),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// Turns a raw exception (which for a proxy/core 500 can be a whole HTML
  /// error page) into one short line. Never surface HTML or a stack of headers
  /// to the user.
  String _friendlyError(Object e) {
    if (e is ReauthFailed) {
      return tl(context, 'That password didn\'t work — please try again.');
    }
    if (e is ReauthUnreachable) {
      return tl(context, 'Could not reach the proxy. '
          'Check your network connection and try again.');
    }
    if (e is DioException) {
      final code = e.response?.statusCode;
      if (code == 407 || code == 401) {
        return tl(context, 'Wrong password — please try again.');
      }
      if (code != null) {
        return tl(context, 'Could not reconnect (error $code). '
            'Check the password and try again.');
      }
      // timeout / no response
      return tl(context, 'Could not reach the proxy. '
          'Check the password and your connection, then try again.');
    }
    // Fallback: first line only, stripped of any HTML.
    var msg = e.toString().replaceAll(RegExp(r'<[^>]*>'), ' ').trim();
    final nl = msg.indexOf('\n');
    if (nl > 0) msg = msg.substring(0, nl);
    if (msg.length > 140) msg = '${msg.substring(0, 140)}…';
    return msg.isEmpty
        ? tl(context, 'Could not save. Please try again.')
        : msg;
  }

  Widget _buildPasswordField() {
    // Locked view: existing stored password, not retyping. Show a masked
    // placeholder that cannot be edited, plus a "Retype password" action.
    if (!_retyping) {
      return InputDecorator(
        decoration: InputDecoration(
          labelText: tl(context, 'Password'),
          suffixIcon: TextButton(
            onPressed: _startRetype,
            child: TText('Retype', style: const TextStyle(fontSize: 12)),
          ),
        ),
        child: Row(
          children: [
            const Expanded(
              child: Text('••••••••••',
                  style: TextStyle(fontSize: 16, letterSpacing: 2)),
            ),
            const Icon(Icons.lock_outline, size: 16, color: Colors.grey),
          ],
        ),
      );
    }

    // Typing view: the user is entering a fresh password → freely revealable,
    // no admin auth. Enter saves and closes.
    return TextFormField(
      controller: _passwordCtrl,
      focusNode: _passwordFocus,
      decoration: InputDecoration(
        labelText: tl(context, 'Password (optional)'),
        helperText: _hasStoredPassword
            ? tl(context, 'Type the new password')
            : null,
        suffixIcon: IconButton(
          icon: Icon(_obscurePassword ? Icons.visibility_off : Icons.visibility),
          tooltip: _obscurePassword ? 'Show' : 'Hide',
          onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
        ),
      ),
      obscureText: _obscurePassword,
      textInputAction: TextInputAction.done,
      onFieldSubmitted: (_) => _save(), // Enter saves + closes
    );
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 450, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.credentialsOnly
                      ? tl(context, 'Proxy Credentials')
                      : (isEditing ? 'Edit Proxy' : 'Create Proxy'),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                if (widget.focusPasswordForReauth) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.orange.withValues(alpha: 0.12),
                      border: Border.all(color: Colors.orange.shade600),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Row(children: [
                      Icon(Icons.key_off, size: 16, color: Colors.orange),
                      SizedBox(width: 6),
                      Flexible(
                        child: TText(
                          'The current password no longer authenticates. '
                          'Enter a new one to reconnect.',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                    ]),
                  ),
                ],
                const SizedBox(height: 16),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (widget.credentialsOnly) ...[
                          Container(
                            key: const Key('proxy-edit-credentials-summary'),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Theme.of(context)
                                  .colorScheme
                                  .surfaceContainerHighest
                                  .withValues(alpha: 0.5),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: Theme.of(context).dividerColor,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _name.isNotEmpty
                                      ? _name
                                      : (_server.isNotEmpty
                                          ? '$_server:$_port'
                                          : tl(context, 'Proxy')),
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (_server.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    '$_server:$_port',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.color,
                                      fontFamily: 'monospace',
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            key: const Key('proxy-edit-username-field'),
                            initialValue: _username,
                            decoration: InputDecoration(
                                labelText: tl(context, 'Username')),
                            onSaved: (v) => _username = (v ?? '').trim(),
                          ),
                          const SizedBox(height: 12),
                          _buildPasswordField(),
                        ] else ...[
                        DropdownButtonFormField<String>(
                          value: _type,
                          decoration: InputDecoration(labelText: tl(context, 'Type')),
                          items: const [
                            DropdownMenuItem(value: 'http', child: TText('HTTP')),
                            DropdownMenuItem(value: 'socks5', child: TText('SOCKS5')),
                            DropdownMenuItem(value: 'ss', child: TText('Shadowsocks')),
                          ],
                          onChanged: isEditing ? null : (v) => setState(() => _type = v!),
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          initialValue: _name,
                          decoration: InputDecoration(labelText: tl(context, 'Name')),
                          onSaved: (v) => _name = (v ?? '').trim(),
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _serverCtrl,
                          decoration: InputDecoration(
                            labelText: _isPacOnly
                                ? tl(context, 'Server (from PAC)')
                                : tl(context, 'Server'),
                            hintText: _isPacOnly
                                ? tl(context, 'Supplied by the PAC URL below')
                                : null,
                          ),
                          enabled: !_isPacOnly,
                          // Required UNLESS a PAC URL is set (PAC-only proxy):
                          // then the PAC supplies the upstream per connection.
                          validator: (v) {
                            if (_pacCtrl.text.trim().isNotEmpty) return null;
                            final val = (v ?? '').trim();
                            return val.isEmpty ? 'Required' : null;
                          },
                          onChanged: (_) => setState(() {}),
                          onSaved: (v) => _server = (_serverCtrl.text.isNotEmpty ? _serverCtrl.text : (v ?? '')).trim(),
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          initialValue: _port.toString(),
                          decoration: InputDecoration(
                            labelText: _isPacOnly
                                ? tl(context, 'Port (from PAC)')
                                : tl(context, 'Port'),
                          ),
                          enabled: !_isPacOnly,
                          keyboardType: TextInputType.number,
                          validator: (v) {
                            // PAC-only: port comes from the PAC directive.
                            if (_pacCtrl.text.trim().isNotEmpty &&
                                _serverCtrl.text.trim().isEmpty) {
                              return null;
                            }
                            final p = int.tryParse(v ?? '');
                            if (p == null || p < 1 || p > 65535) return 'Invalid port';
                            return null;
                          },
                          onSaved: (v) => _port = int.tryParse(v ?? '') ?? 1080,
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _pacCtrl,
                          decoration: InputDecoration(
                            labelText: tl(context, 'PAC URL (optional)'),
                            hintText: 'http://proxy.company.com/proxy.pac',
                            helperText: _isPacOnly
                                ? tl(context, 'PAC-only: this PAC picks the upstream proxy per site. '
                                    'Any username/password below is used for every proxy it selects.')
                                : tl(context, 'Leave Server blank to use the PAC alone, or set a Server to '
                                    'gate that server with this PAC.'),
                            helperMaxLines: 3,
                          ),
                          keyboardType: TextInputType.url,
                          onChanged: (_) => setState(() {}),
                          onSaved: (v) => _pacUrl = v?.trim() ?? '',
                        ),
                        if (isEditing && (_pacCtrl.text.trim().isNotEmpty || _pacUrl.trim().isNotEmpty)) ...[
                          const SizedBox(height: 4),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              icon: const Icon(Icons.alt_route, size: 14),
                              label: Text(tl(context, 'View PAC Rules & Test'),
                                  style: const TextStyle(fontSize: 11.5)),
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () {
                                PacRulesDialog.show(
                                  context: context,
                                  coreManager: widget.coreManager,
                                  proxyId: widget.initialValue!.id,
                                  proxyName: _name.isNotEmpty ? _name : _server,
                                  initialPacUrl: _pacCtrl.text.trim().isNotEmpty ? _pacCtrl.text.trim() : _pacUrl.trim(),
                                );
                              },
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        TextFormField(
                          initialValue: _username,
                          decoration: InputDecoration(labelText: tl(context, 'Username (optional)')),
                          onSaved: (v) => _username = (v ?? '').trim(),
                        ),
                        const SizedBox(height: 12),
                        _buildPasswordField(),
                        const SizedBox(height: 16),
                        DropdownButtonFormField<String>(
                          value: _passwordMode,
                          decoration: InputDecoration(labelText: tl(context, 'Password Mode')),
                          items: const [
                            DropdownMenuItem(value: 'persistent', child: TText('Persistent')),
                            DropdownMenuItem(value: 'one-time', child: TText('One-time (clears on switch)')),
                            DropdownMenuItem(value: 'timed', child: TText('Timed (auto-expires)')),
                          ],
                          onChanged: (v) => setState(() => _passwordMode = v!),
                        ),
                        if (_passwordMode == 'timed') ...[
                          const SizedBox(height: 12),
                          TextFormField(
                            initialValue: _passwordTTLMinutes.toString(),
                            decoration: InputDecoration(
                              labelText: tl(context, 'Expires after (minutes)'),
                            ),
                            keyboardType: TextInputType.number,
                            validator: (v) {
                              final m = int.tryParse(v ?? '');
                              if (m == null || m < 1) return 'Must be at least 1 minute';
                              return null;
                            },
                            onSaved: (v) => _passwordTTLMinutes = int.tryParse(v ?? '') ?? 60,
                          ),
                        ],
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _isLoading ? null : () => Navigator.of(context).pop(),
                      child: const TText('Cancel'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _isLoading ? null : _save,
                      child: _isLoading
                          ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : TText(isEditing ? 'Save' : 'Create'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
