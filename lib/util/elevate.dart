import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:lux/util/app_log.dart';

var sudoCommandPath = "/usr/bin/osascript";

/// Canonical installed location of the real core binary.
///
/// Always use this for the sudoers rule rather than the path derived at
/// runtime: the derived path changes between dev builds and after an update,
/// which silently invalidates the NOPASSWD entry.
const canonicalRealCorePath =
    '/Applications/Lux.app/Contents/Frameworks/App.framework/Resources/flutter_assets/assets/bin/lux_core_real';

const _helperDir = '/Library/PrivilegedHelperTools/com.github.igoogolx.lux';

/// Builds the `/etc/sudoers.d/lux_core` body granting the NOPASSWD rules Lux
/// needs to configure TUN + system proxy.
///
/// Scoped to the `%staff` group rather than a single username: on macOS every
/// local human account (Admin and Standard alike) belongs to group `staff`
/// (GID 20), while system daemons do not. One admin approval therefore covers
/// ALL existing and future standard accounts on a shared Mac, and re-running
/// setup under a second account never overwrites the first account's access.
///
/// Rules stay pinned to the exact root-owned binary and helper-script paths so
/// the grant can never be widened to an arbitrary command.
String buildSudoersContent(String canonicalRealCorePath, String helperDir) {
  return '%staff ALL=(root) NOPASSWD: $canonicalRealCorePath *\n'
      '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_proxy_apply.sh *\n'
      '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_proxy_clear.sh\n'
      '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_cert_install.sh\n'
      '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_updater.sh\n';
}

Future<String?> getFileOwner(String path) async {
  var result = await Process.run("ls", ["-l", path]);

  var output = result.stdout.toString().trim();

  if (output.isEmpty) {
    return null;
  } else {
    output = output.split("\n").last;

    var parts =
        output.split(" ").where((element) => element.isNotEmpty).toList();

    return parts[2];
  }
}

/// Checks whether the NOPASSWD sudoers entry exists AND actually authorises
/// the real core binary.
///
/// The sudoers file is root-owned 0440 so we cannot read it. Instead we ask
/// sudo itself via `sudo -n -l <path>`, which succeeds only when a NOPASSWD
/// rule covers that exact path.
/// Public entry point to the sudoers check, used by core_manager to decide
/// whether macOS can elevate without prompting.
Future<bool> isSudoersConfigured() => _isSudoersConfigured();

Future<bool> _isSudoersConfigured() async {
  final sudoersFile = File('/etc/sudoers.d/lux_core');
  if (!await sudoersFile.exists()) return false;
  try {
    final result = await Process.run(
      'sudo',
      ['-n', '-l', canonicalRealCorePath],
      runInShell: false,
    ).timeout(const Duration(seconds: 3));
    return result.exitCode == 0;
  } catch (_) {
    // Timed out or sudo unavailable. `sudo -n -l <path>` is a fast, local
    // check that returns promptly when a NOPASSWD rule exists; it only hangs
    // or errors when something is broken (e.g. a stale/invalid sudoers file,
    // or sudo waiting on a password it can't ask for non-interactively).
    // Returning `false` here means the fast path is skipped and setup runs
    // again, rather than blindly launching with `sudo -n` which would then
    // fail immediately and leave the core unable to start.
    return false;
  }
}

/// Checks if the core binary has been split into wrapper + `_real`.
Future<bool> _isWrapped(String corePath) async {
  return File('${corePath}_real').exists();
}

/// Grants lux_core the privileges it needs to create a TUN interface and
/// configure the system proxy.
///
/// Rather than making the core binary setuid, we split it in two:
///
///   lux_core       plain 755 shell script -> `exec sudo lux_core_real "$@"`
///   lux_core_real  the actual binary, root:wheel 4755
///
/// A setuid binary runs with euid=0 but ruid=501. Routing through sudo yields
/// ruid=0 as well, which is what the privileged network configuration path
/// requires. Going through sudo also means macOS validates a real
/// authorisation rather than an unsigned setuid bit.
///
/// Mode 4755 (not 770) matters: `other` needs read+execute, because the
/// invoking user is typically in `staff`, not `wheel`. Dropping those bits is
/// what produces "Permission denied" at exec time.
Future<int> elevate(String path, message) async {
  final res = await elevateWithStatus(path, message);
  return res.code;
}

Future<({int code, bool prompted, String stderr, bool cancelled})>
    elevateWithStatus(String path, message) async {
  appLog('CORE', 'elevate() checking wrapper and sudoers...');
  if (await _isWrapped(path) && await _isSudoersConfigured()) {
    appLog('CORE', 'elevate() fast path — already configured');
    debugPrint('Elevation already configured via sudoers, skipping prompt.');
    return (code: 0, prompted: false, stderr: '', cancelled: false);
  }
  appLog('CORE', 'elevate() running osascript setup prompt');

  final dir = File(path).parent.path;
  final realPath = '$dir/lux_core_real';
  final user = Platform.environment['USER'] ?? 'root';
  final sudoersContent = buildSudoersContent(canonicalRealCorePath, _helperDir);

  // Write the setup steps to a per-invocation temp script inside a unique temp
  // directory. A shared, hardcoded `/tmp/lux_elevate_setup.sh` was root-owned
  // after the first user ran setup, so a second standard account hit
  // "Permission denied" trying to overwrite it. A unique dir per run avoids
  // that collision entirely and is cleaned up in the finally block below.
  final tempDir = Directory.systemTemp.createTempSync('lux_elevate_');
  final scriptFile = File('${tempDir.path}/lux_elevate_setup.sh');
  final scriptContent = '''#!/bin/bash
set -e
BIN="$path"
REAL="$realPath"
USER_NAME="$user"

# Clear quarantine first. macOS blocks mv/chmod on downloaded apps until this
# is done, and it requires root — which we have inside this osascript block.
xattr -cr /Applications/Lux.app 2>/dev/null || true

# Split the binary out — handles updates where _real already exists from a
# previous version (must be replaced with the new binary).
if [ ! -f "\$REAL" ]; then
  mv "\$BIN" "\$REAL"
elif ! grep -q "exec sudo" "\$BIN" 2>/dev/null; then
  # lux_core is a new binary and _real is stale — replace it
  rm -f "\$REAL"
  mv "\$BIN" "\$REAL"
fi

# Wrapper: a plain script, NOT setuid. The kernel ignores setuid on
# interpreted files, and stripping the read bit makes it unexecutable.
printf '#!/bin/bash\\nexec sudo "$realPath" "\$@"\\n' > "\$BIN"
chmod 755 "\$BIN"

chown root:wheel "\$REAL"
chmod 4755 "\$REAL"

mkdir -p $_helperDir
chown "\$USER_NAME":staff $_helperDir
chmod 755 $_helperDir

# NOPASSWD rules scoped to the staff group so every local human account (Admin
# and Standard) is covered by a single one-time admin approval. The core uses
# the canonical installed path so the rule survives updates and dev builds.
cat > /etc/sudoers.d/lux_core << 'SUDOERS'
$sudoersContent
SUDOERS
chown root:wheel /etc/sudoers.d/lux_core
chmod 0440 /etc/sudoers.d/lux_core

# Reject a malformed sudoers file rather than leaving it in place, which
# would break sudo entirely.
if ! visudo -c -f /etc/sudoers.d/lux_core >/dev/null 2>&1; then
  rm -f /etc/sudoers.d/lux_core
  echo "sudoers validation failed; entry removed" >&2
  exit 1
fi

# Touch ID for sudo. Write sudo_local, which survives OS updates, then
# include it from /etc/pam.d/sudo (that file IS reset by updates).
SUDO_LOCAL=/etc/pam.d/sudo_local
if [ ! -f "\$SUDO_LOCAL" ] || ! grep -qE '^auth[[:space:]]+sufficient[[:space:]]+pam_tid\\.so' "\$SUDO_LOCAL" 2>/dev/null; then
  cat > "\$SUDO_LOCAL" << 'PAM'
# sudo_local: local config which survives system updates and is included by sudo
auth       sufficient     pam_tid.so
PAM
fi
PAM_SUDO=/etc/pam.d/sudo
if ! grep -q "sudo_local" "\$PAM_SUDO" 2>/dev/null; then
  sed -i '' '1a\\
auth       include        sudo_local' "\$PAM_SUDO" 2>/dev/null || true
fi
''';

  try {
    await scriptFile.writeAsString(scriptContent);
    await Process.run('chmod', ['+x', scriptFile.path]);

    // Single-quote the per-run script path for the inner `bash` invocation so a
    // temp path containing spaces or shell metacharacters (e.g. a TMPDIR under
    // a user folder) cannot word-split or be reinterpreted. Embedded single
    // quotes are closed, escaped as '\'', and reopened. The resulting shell
    // command is then escaped for the osascript string literal (backslashes and
    // double quotes) so the `do shell script` argument stays well-formed.
    final shellQuotedPath =
        "'${scriptFile.path.replaceAll("'", r"'\''")}'";
    final escapedShellCommand = 'bash $shellQuotedPath'
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"');
    final escapedScript =
        'do shell script "$escapedShellCommand" with prompt "$message" with administrator privileges';

    final process = await Process.start(sudoCommandPath, ["-e", escapedScript]);

    process.stdout.transform(utf8.decoder).forEach(debugPrint);
    final stderrBuf = StringBuffer();
    process.stderr.transform(utf8.decoder).forEach((chunk) {
      stderrBuf.write(chunk);
      debugPrint(chunk);
    });
    final code = await process.exitCode;
    final stderrText = stderrBuf.toString();

    // osascript reports a cancelled authentication prompt (user clicked Cancel,
    // or a standard account failed to supply admin credentials) as exit code 1
    // with a "User canceled" / "-128" / auth-failure message on stderr. Surface
    // it so callers can fall back to limited mode instead of treating it as a
    // generic setup failure.
    final cancelled = isUserCancelled(code, stderrText);

    appLog('CORE',
        'elevate() setup exited $code (cancelled=$cancelled)');
    return (code: code, prompted: true, stderr: stderrText, cancelled: cancelled);
  } finally {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  }
}

/// Detects a cancelled / auth-failed macOS `osascript ... with administrator
/// privileges` prompt.
///
/// When the user clicks Cancel, osascript exits non-zero with
/// "User canceled." and error number -128. A standard (non-admin) account that
/// cannot authenticate surfaces an authentication-failure message instead.
/// Either case means elevation cannot be satisfied interactively, so Lux
/// should fall back to unprivileged Limited Mode rather than loop on the prompt.
bool isUserCancelled(int exitCode, String stderr) {
  if (exitCode == 0) return false;
  final lower = stderr.toLowerCase();
  return lower.contains('user canceled') ||
      lower.contains('user cancelled') ||
      lower.contains('-128') ||
      lower.contains('authentication') ||
      lower.contains('auth failure') ||
      lower.contains('not authorized');
}
