import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/core/policy_config.dart';
import 'package:lux/l10n/app_localizations.dart';
import 'package:lux/model/app.dart';
import 'package:lux/pages/proxies_page.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/elevate.dart';
import 'package:lux/util/policy_writer.dart';
import 'package:lux/util/windows_service.dart';
import 'package:lux/widget/app_header_bar.dart';
import 'package:lux/widget/app_sidebar.dart';
import 'package:lux/widget/command_palette_dialog.dart';
import 'package:lux/widget/lux_icons.dart';
import 'package:lux/widget/proxy_edit_dialog.dart';
import 'package:lux/widget/proxy_item_action_menu.dart';
import 'package:provider/provider.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'test_env.dart';

class _FakePolicyCoreManager extends CoreManager {
  _FakePolicyCoreManager({
    required AppStateModel appState,
    this.proxies = const [],
    this.selectedId = '',
    Map<String, Map<String, dynamic>>? rawDetails,
  })  : rawDetails = rawDetails ?? {},
        super(
          '127.0.0.1:1',
          null,
          'test-token',
          _noop,
          appState: appState,
          connectivityStream: const Stream.empty(),
          checkConnectivity: () async => [ConnectivityResult.wifi],
        );

  static void _noop() {}

  List<ProxyItem> proxies;
  String selectedId;
  Map<String, Map<String, dynamic>> rawDetails;
  final List<({String id, Map<String, dynamic> payload})> updatedPayloads = [];
  int selectProxyCalls = 0;

  @override
  Future<ProxyList> getProxyList() async => ProxyList(proxies, selectedId);

  @override
  Future<SubscriptionList> getSubscriptionList() async => SubscriptionList([]);

  @override
  Future<RuleList> getRuleList() async =>
      RuleList(const ['proxy_all', 'custom_rules', 'bypass_all'], 'proxy_all');

  @override
  Future<bool> getIsStarted() async => appState.isStarted;

  @override
  Future<String> getCurProxyInfo() async =>
      proxies.where((p) => p.id == selectedId).firstOrNull?.name ?? '';

  @override
  Future<Setting> getSetting() async => Setting(
        mode: ProxyMode.mixed,
        autoLaunch: false,
        autoConnect: false,
        defaultInterface: '',
        localServerPort: 1090,
        allowLan: false,
        bypassCidrs: const [],
        sendAppIdentity: false,
        appIdentitySecret: '',
        hijackDns: false,
        autoModeEnabled: false,
        autoModeType: '',
        autoModeUrl: '',
      );

  @override
  Future<WebSocketChannel?> getTrafficChannel() async => null;

  @override
  Future<WebSocketChannel?> getRuntimeStatusChannel() async => null;

  @override
  Future<void> selectProxy(String id) async {
    selectProxyCalls++;
    selectedId = id;
  }

  @override
  Future<void> notifyManualSelect(String proxyId, String proxyName) async {}

  @override
  Future<ProxyDetail?> getProxyDetail(String id) async {
    final raw = rawDetails[id];
    if (raw == null) return null;
    return ProxyDetail.fromJson(Map<String, dynamic>.from(raw));
  }

  @override
  Future<void> updateProxy(String id, Map<String, dynamic> proxy) async {
    updatedPayloads.add((id: id, payload: Map<String, dynamic>.from(proxy)));
    rawDetails[id] = Map<String, dynamic>.from(proxy);
  }
}

Widget _wrapApp(AppStateModel appState, Widget child) {
  return ChangeNotifierProvider<AppStateModel>.value(
    value: appState,
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('en')],
      builder: (context, w) {
        initTr(context);
        return w!;
      },
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    installTestEnv(version: '1.50.180');
  });

  group('MachinePolicy & PolicyStatus JSON contract', () {
    test('round-trips full schema and defaults allowProxySwitching to true', () {
      const policy = MachinePolicy(
        version: 1,
        promptCredsOnLogin: 'login',
        restrictStandardUsers: true,
        clearCredsOnLogoff: true,
        allowProxySwitching: true,
        lockQuit: false,
        defaultMode: 'mixed',
      );
      final encoded = policy.toJson();
      expect(encoded, {
        'version': 1,
        'promptCredsOnLogin': 'login',
        'promptAdmins': true,
        'restrictStandardUsers': true,
        'clearCredsOnLogoff': true,
        'allowProxySwitching': true,
        'lockQuit': false,
        'defaultMode': 'mixed',
      });
      expect(MachinePolicy.fromJson(encoded), equals(policy));

      // Omitting allowProxySwitching and promptAdmins defaults both to true.
      final minimal = MachinePolicy.fromJson(const {'version': 1});
      expect(minimal.allowProxySwitching, isTrue);
      expect(minimal.promptAdmins, isTrue);
      expect(minimal.restrictStandardUsers, isFalse);
      expect(minimal.clearCredsOnLogoff, isFalse);
      expect(minimal.lockQuit, isFalse);
      expect(minimal.promptCredsOnLogin, '');
      expect(minimal.defaultMode, '');

      // Explicit false is preserved.
      final locked = MachinePolicy.fromJson(const {
        'promptAdmins': false,
        'allowProxySwitching': false,
        'lockQuit': true,
      });
      expect(locked.promptAdmins, isFalse);
      expect(locked.allowProxySwitching, isFalse);
      expect(locked.lockQuit, isTrue);
      expect(MachinePolicy.fromJson(locked.toJson()), equals(locked));
    });

    test('PolicyStatus round-trips and unmanaged default is non-restrictive', () {
      expect(PolicyStatus.unmanaged.managed, isFalse);
      expect(PolicyStatus.unmanaged.isRestricted, isFalse);

      final status = PolicyStatus.fromJson(const {
        'managed': true,
        'isAdmin': false,
        'isRestricted': true,
        'seedPresent': true,
        'osSessionId': 'sess-abc-123',
        'policy': {
          'version': 1,
          'promptCredsOnLogin': 'always',
          'promptAdmins': false,
          'restrictStandardUsers': true,
          'clearCredsOnLogoff': true,
          'allowProxySwitching': false,
          'lockQuit': true,
          'defaultMode': 'system',
        },
      });
      expect(status.managed, isTrue);
      expect(status.isAdmin, isFalse);
      expect(status.isRestricted, isTrue);
      expect(status.seedPresent, isTrue);
      expect(status.osSessionId, 'sess-abc-123');
      expect(status.policy.promptCredsOnLogin, 'always');
      expect(status.policy.promptAdmins, isFalse);
      expect(status.policy.allowProxySwitching, isFalse);
      expect(status.policy.lockQuit, isTrue);
      expect(status.policy.defaultMode, 'system');
      expect(PolicyStatus.fromJson(status.toJson()), equals(status));
    });

    test('platform policy and seed paths match Go core contract', () {
      expect(machinePolicyPath(isWindows: true, isMacOS: false),
          r'C:\ProgramData\Lux\policy.json');
      expect(machineSeedConfigPath(isWindows: true, isMacOS: false),
          r'C:\ProgramData\Lux\seed_config.json');
      expect(machinePolicyPath(isWindows: false, isMacOS: true),
          '/Library/Application Support/Lux/policy.json');
      expect(machineSeedConfigPath(isWindows: false, isMacOS: true),
          '/Library/Application Support/Lux/seed_config.json');
      expect(machinePolicyPath(isWindows: false, isMacOS: false),
          '/etc/lux/policy.json');
      expect(machineSeedConfigPath(isWindows: false, isMacOS: false),
          '/etc/lux/seed_config.json');
    });

    test('readLocalMachinePolicy handles missing, valid, and corrupt files',
        () async {
      final dir = Directory.systemTemp.createTempSync('lux_policy_test_');
      try {
        final missing = '${dir.path}/missing.json';
        expect(readLocalMachinePolicySync(pathOverride: missing), isNull);
        expect(await readLocalMachinePolicy(pathOverride: missing), isNull);

        final valid = File('${dir.path}/policy.json');
        valid.writeAsStringSync(jsonEncode({
          'version': 1,
          'promptCredsOnLogin': 'login',
          'restrictStandardUsers': true,
          'clearCredsOnLogoff': true,
          'allowProxySwitching': true,
          'lockQuit': false,
          'defaultMode': 'mixed',
        }));
        final parsed = await readLocalMachinePolicy(pathOverride: valid.path);
        expect(parsed, isNotNull);
        expect(parsed!.promptCredsOnLogin, 'login');
        expect(parsed.restrictStandardUsers, isTrue);

        final corrupt = File('${dir.path}/corrupt.json');
        corrupt.writeAsStringSync('{not valid json');
        expect(readLocalMachinePolicySync(pathOverride: corrupt.path), isNull);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('stripCredentialsFromConfigMap', () {
    test('strips creds from http/socks5 under Go "proxy" key without mutating input', () {
      final raw = <String, dynamic>{
        'proxy': [
          {
            'id': 'p1',
            'name': 'Corp HTTP',
            'type': 'http',
            'server': 'proxy.corp.local',
            'port': 8080,
            'username': 'alice',
            'password': 'secret',
            'passwd': 'legacy',
            'auth_str': 'alice:secret',
          },
          {
            'id': 'p2',
            'name': 'Corp SOCKS5',
            'type': 'socks5',
            'server': 'socks.corp.local',
            'port': 1080,
            'username': 'bob',
            'password': 'pw2',
          },
          {
            'id': 'p3',
            'name': 'SS Key',
            'type': 'ss',
            'server': 'ss.example.com',
            'port': 8388,
            'password': 'psk-keep-me',
          },
        ],
        'rules': ['DOMAIN-SUFFIX,corp.local,DIRECT'],
        'setting': {'mode': 'tun', 'autoConnect': true},
      };

      final stripped =
          stripCredentialsFromConfigMap(raw, defaultMode: 'mixed');

      // Original map must stay completely untouched.
      final origProxies = raw['proxy'] as List;
      expect((origProxies[0] as Map)['username'], 'alice');
      expect((origProxies[0] as Map)['password'], 'secret');
      expect((origProxies[0] as Map)['passwd'], 'legacy');
      expect((origProxies[0] as Map)['auth_str'], 'alice:secret');
      expect((raw['setting'] as Map)['mode'], 'tun');

      // Cloned map strips credentials from http/socks5 only.
      final newProxies = stripped['proxy'] as List;
      final http = newProxies[0] as Map<String, dynamic>;
      expect(http['name'], 'Corp HTTP');
      expect(http['server'], 'proxy.corp.local');
      expect(http['port'], 8080);
      expect(http.containsKey('username'), isFalse);
      expect(http.containsKey('password'), isFalse);
      expect(http.containsKey('passwd'), isFalse);
      expect(http.containsKey('auth_str'), isFalse);

      final socks = newProxies[1] as Map<String, dynamic>;
      expect(socks['name'], 'Corp SOCKS5');
      expect(socks['server'], 'socks.corp.local');
      expect(socks['port'], 1080);
      expect(socks.containsKey('username'), isFalse);
      expect(socks.containsKey('password'), isFalse);

      // Shadowsocks key & rules are preserved.
      expect((newProxies[2] as Map)['password'], 'psk-keep-me');
      expect(stripped['rules'], ['DOMAIN-SUFFIX,corp.local,DIRECT']);

      // Default mode applied, existing setting keys preserved.
      expect((stripped['setting'] as Map)['mode'], 'mixed');
      expect((stripped['setting'] as Map)['autoConnect'], isTrue);
    });

    test('also strips creds from http/socks5 under "proxies" key without mutating input', () {
      final raw = <String, dynamic>{
        'proxies': [
          {
            'id': 'p1',
            'name': 'Legacy HTTP',
            'type': 'http',
            'server': 'legacy.corp.local',
            'port': 8080,
            'username': 'admin',
            'password': 'secret',
            'passwd': 'legacy',
            'auth_str': 'admin:secret',
          },
          {
            'id': 'p2',
            'name': 'Legacy SOCKS5',
            'type': 'socks5',
            'server': 'legacy-socks.corp.local',
            'port': 1080,
            'username': 'bob',
            'password': 'pw2',
          },
          {
            'id': 'p3',
            'name': 'SS Key',
            'type': 'ss',
            'server': 'ss.example.com',
            'port': 8388,
            'password': 'psk-keep-me',
          },
        ],
        'rules': ['DOMAIN-SUFFIX,corp.local,DIRECT'],
      };

      final stripped = stripCredentialsFromConfigMap(raw);

      final origProxies = raw['proxies'] as List;
      expect((origProxies[0] as Map)['username'], 'admin');
      expect((origProxies[0] as Map)['password'], 'secret');

      final newProxies = stripped['proxies'] as List;
      final http = newProxies[0] as Map<String, dynamic>;
      expect(http['server'], 'legacy.corp.local');
      expect(http['port'], 8080);
      expect(http['name'], 'Legacy HTTP');
      expect(http.containsKey('username'), isFalse);
      expect(http.containsKey('password'), isFalse);
      expect(http.containsKey('passwd'), isFalse);
      expect(http.containsKey('auth_str'), isFalse);

      final socks = newProxies[1] as Map<String, dynamic>;
      expect(socks.containsKey('username'), isFalse);
      expect(socks.containsKey('password'), isFalse);
      expect((newProxies[2] as Map)['password'], 'psk-keep-me');
      expect(stripped['rules'], ['DOMAIN-SUFFIX,corp.local,DIRECT']);
    });

    test('assertNoHttpSocksCredentialsInSeedMap throws on leaked creds in proxy or proxies', () {
      for (final key in const ['proxy', 'proxies']) {
        for (final field in const ['username', 'password', 'passwd', 'auth_str']) {
          final bad = <String, dynamic>{
            key: [
              {
                'type': 'http',
                'server': 'proxy.corp.local',
                'port': 8080,
                field: 'leaked',
              },
            ],
          };
          expect(
            () => assertNoHttpSocksCredentialsInSeedMap(bad),
            throwsA(isA<StateError>()),
            reason: 'Expected throw for non-empty $field under "$key"',
          );
        }
      }

      // Clean map (and non-http/socks5 secret) passes.
      expect(
        () => assertNoHttpSocksCredentialsInSeedMap({
          'proxy': [
            {'type': 'http', 'server': 'proxy.corp.local', 'port': 8080},
            {'type': 'socks5', 'server': 'socks.corp.local', 'port': 1080, 'password': ''},
            {'type': 'ss', 'server': 'ss.example.com', 'port': 8388, 'password': 'psk'},
          ],
          'proxies': [
            {'type': 'http', 'server': 'legacy.local', 'port': 3128},
          ],
        }),
        returnsNormally,
      );
    });
  });

  group('effectivePromptCredsOnLoginMode', () {
    test('non-empty machine policy overrides local prefs', () {
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'off',
          machinePolicy: const MachinePolicy(promptCredsOnLogin: 'always'),
        ),
        'always',
      );
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'always',
          machinePolicy: const MachinePolicy(promptCredsOnLogin: 'login'),
        ),
        'login',
      );
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'always',
          machinePolicy: const MachinePolicy(promptCredsOnLogin: 'off'),
        ),
        'off',
      );
    });

    test('falls back to local prefs when machine policy is null or empty', () {
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'login',
          machinePolicy: null,
        ),
        'login',
      );
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'always',
          machinePolicy: const MachinePolicy(promptCredsOnLogin: ''),
        ),
        'always',
      );
    });

    test('respects promptAdmins for administrator accounts', () {
      const policySkipAdmins = MachinePolicy(
        promptCredsOnLogin: 'login',
        promptAdmins: false,
      );
      const policyPromptAdmins = MachinePolicy(
        promptCredsOnLogin: 'login',
        promptAdmins: true,
      );

      // Standard user is always governed by machine policy.
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'off',
          machinePolicy: policySkipAdmins,
          isAdmin: false,
        ),
        'login',
      );
      // Admin bypasses machine policy when promptAdmins is false.
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'off',
          machinePolicy: policySkipAdmins,
          isAdmin: true,
        ),
        'off',
      );
      // Admin follows local prefs when promptAdmins is false.
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'always',
          machinePolicy: policySkipAdmins,
          isAdmin: true,
        ),
        'always',
      );
      // Admin is governed by machine policy when promptAdmins is true.
      expect(
        effectivePromptCredsOnLoginMode(
          localPrefsMode: 'off',
          machinePolicy: policyPromptAdmins,
          isAdmin: true,
        ),
        'login',
      );
    });
  });

  group('shouldClearCredsForPolicy', () {
    const clearPolicySkipAdmins = MachinePolicy(
      promptCredsOnLogin: 'login',
      promptAdmins: false,
      clearCredsOnLogoff: true,
    );
    const clearPolicyPromptAdmins = MachinePolicy(
      promptCredsOnLogin: 'login',
      promptAdmins: true,
      clearCredsOnLogoff: true,
    );

    test('clears for standard users on logoff and exit when policy enables it',
        () {
      expect(
        shouldClearCredsForPolicy(
          machinePolicy: clearPolicySkipAdmins,
          effectiveMode: 'login',
          isAdmin: false,
          isLogoffOrUserSwitch: true,
        ),
        isTrue,
      );
      expect(
        shouldClearCredsForPolicy(
          machinePolicy: clearPolicySkipAdmins,
          effectiveMode: 'login',
          isAdmin: false,
          isLogoffOrUserSwitch: false,
        ),
        isTrue,
      );
    });

    test('skips policy clear for admins when promptAdmins is false', () {
      expect(
        shouldClearCredsForPolicy(
          machinePolicy: clearPolicySkipAdmins,
          effectiveMode: 'off',
          isAdmin: true,
          isLogoffOrUserSwitch: true,
        ),
        isFalse,
      );
      expect(
        shouldClearCredsForPolicy(
          machinePolicy: clearPolicySkipAdmins,
          effectiveMode: 'off',
          isAdmin: true,
          isLogoffOrUserSwitch: false,
        ),
        isFalse,
      );
      // Local 'always' still clears on exit for admins.
      expect(
        shouldClearCredsForPolicy(
          machinePolicy: clearPolicySkipAdmins,
          effectiveMode: 'always',
          isAdmin: true,
          isLogoffOrUserSwitch: false,
        ),
        isTrue,
      );
    });

    test('clears for admins when promptAdmins is true', () {
      expect(
        shouldClearCredsForPolicy(
          machinePolicy: clearPolicyPromptAdmins,
          effectiveMode: 'login',
          isAdmin: true,
          isLogoffOrUserSwitch: true,
        ),
        isTrue,
      );
      expect(
        shouldClearCredsForPolicy(
          machinePolicy: clearPolicyPromptAdmins,
          effectiveMode: 'login',
          isAdmin: true,
          isLogoffOrUserSwitch: false,
        ),
        isTrue,
      );
    });
  });

  group('OS admin check & elevation scripts', () {
    test('parseWindowsWhoamiGroupsIsAdmin matches well-known SID S-1-5-32-544',
        () {
      expect(
        parseWindowsWhoamiGroupsIsAdmin(
          '"BUILTIN\\Administradores","Alias","S-1-5-32-544","Mandatory group"',
        ),
        isTrue,
      );
      expect(
        parseWindowsWhoamiGroupsIsAdmin(
          '"BUILTIN\\Users","Alias","S-1-5-32-545","Mandatory group"',
        ),
        isFalse,
      );
    });

    test('buildSudoersContent uses %staff and ONLY lux_core_real', () {
      const canonical =
          '/Applications/Lux.app/Contents/Frameworks/App.framework/Resources/flutter_assets/assets/bin/lux_core_real';
      final content = buildSudoersContent(canonical);
      final lines = content
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      expect(lines, ['%staff ALL=(root) NOPASSWD: $canonical *']);
      expect(content.contains('/bin/bash'), isFalse);
      expect(content.contains('lux_updater.sh'), isFalse);
    });

    test('macOS LaunchAgent plist targets Aqua session with launch_from_startup',
        () {
      final plist = buildMacOsLaunchAgentPlist();
      expect(plist.contains('<string>com.github.igoogolx.lux.login</string>'),
          isTrue);
      expect(plist.contains('<string>/Applications/Lux.app/Contents/MacOS/Lux</string>'),
          isTrue);
      expect(plist.contains('<string>Aqua</string>'), isTrue);
      expect(plist.contains('<string>launch_from_startup</string>'), isTrue);
      expect(plist.contains('<true/>'), isTrue);
    });

    test('Windows service and policy scripts enforce strict SID ACLs', () {
      const exitCheck =
          r'if ($LASTEXITCODE -ne 0) { throw "icacls failed with exit code $LASTEXITCODE" }';
      final svcScript =
          WindowsServiceClient.buildInstallInnerScript(r'C:\Program Files\lux\data\flutter_assets\assets\bin\lux_core.exe');
      expect(svcScript.contains(r'C:\ProgramData\LuxService\private'), isTrue);
      expect(svcScript.contains(r'C:\ProgramData\Lux'), isTrue);
      expect(exitCheck.allMatches(svcScript).length, 4);

      final policyScript = buildWindowsPolicyApplyInnerScript(
        stagedPolicyPath: r'C:\Temp\policy.json',
        stagedSeedPath: r'C:\Temp\seed_config.json',
        enableAllUsersAutostart: true,
        executablePath: r'C:\Program Files\lux\lux.exe',
      );
      expect(policyScript.contains('*S-1-5-18:(OI)(CI)F'), isTrue);
      expect(policyScript.contains('*S-1-5-32-544:(OI)(CI)F'), isTrue);
      expect(policyScript.contains('*S-1-5-32-545:(OI)(CI)RX'), isTrue);
      expect(exitCheck.allMatches(policyScript).length, 1);
      expect(policyScript.contains(r'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'), isTrue);
      expect(policyScript.contains('launch_from_startup'), isTrue);

      final rmScript = buildWindowsPolicyRemoveInnerScript();
      expect(rmScript.contains('policy.json'), isTrue);
      expect(rmScript.contains('seed_config.json'), isTrue);
      expect(rmScript.contains(r'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'), isTrue);
    });
  });

  group('ProxyEditDialog(credentialsOnly: true)', () {
    testWidgets('hides server/port/type/PAC/mode and edits only user & pass',
        (tester) async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final raw = <String, dynamic>{
        'id': 'p1',
        'name': 'Office Proxy',
        'type': 'http',
        'server': 'proxy.office.local',
        'port': 8080,
        'username': 'olduser',
        'password': '',
        'passwordMode': 'persistent',
      };
      final mgr = _FakePolicyCoreManager(
        appState: appState,
        proxies: [ProxyItem.fromJson(raw)],
        selectedId: 'p1',
        rawDetails: {'p1': raw},
      );
      var saved = false;

      await tester.pumpWidget(
        _wrapApp(
          appState,
          ProxyEditDialog(
            coreManager: mgr,
            initialValue: ProxyDetail.fromJson(raw),
            credentialsOnly: true,
            onSaved: () => saved = true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Summary shows read-only name + host:port.
      expect(find.byKey(const Key('proxy-edit-credentials-summary')),
          findsOneWidget);
      expect(find.text('Office Proxy'), findsOneWidget);
      expect(find.text('proxy.office.local:8080'), findsOneWidget);

      // Only Username + Password fields are present.
      expect(find.byKey(const Key('proxy-edit-username-field')), findsOneWidget);
      expect(find.text('Type'), findsNothing);
      expect(find.text('Server'), findsNothing);
      expect(find.text('Port'), findsNothing);
      expect(find.text('PAC URL (optional)'), findsNothing);
      expect(find.text('Password Mode'), findsNothing);

      // Edit username & password and save.
      await tester.enterText(
          find.byKey(const Key('proxy-edit-username-field')), 'newuser');
      final passField = find.byType(TextFormField).last;
      await tester.enterText(passField, 'newpass123');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(saved, isTrue);
      expect(mgr.updatedPayloads, hasLength(1));
      final payload = mgr.updatedPayloads.single.payload;
      expect(payload['username'], 'newuser');
      expect(payload['password'], 'newpass123');
      expect(payload['server'], 'proxy.office.local');
      expect(payload['port'], 8080);
      expect(payload['type'], 'http');
    });
  });

  group('Restricted standard user UI lockdown', () {
    test('AppStateModel respects allowProxySwitching and lockQuit', () {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      expect(appState.isRestrictedStandardUser, isFalse);
      expect(appState.allowProxySwitching, isTrue);
      expect(appState.isQuitLocked, isFalse);

      appState.updatePolicyStatus(const PolicyStatus(
        managed: true,
        isAdmin: false,
        isRestricted: true,
        policy: MachinePolicy(
          restrictStandardUsers: true,
          allowProxySwitching: false,
          lockQuit: true,
        ),
      ));
      expect(appState.isRestrictedStandardUser, isTrue);
      expect(appState.allowProxySwitching, isFalse);
      expect(appState.isQuitLocked, isTrue);

      appState.updatePolicyStatus(const PolicyStatus(
        managed: true,
        isAdmin: false,
        isRestricted: true,
        policy: MachinePolicy(
          restrictStandardUsers: true,
          allowProxySwitching: true,
          lockQuit: false,
        ),
      ));
      expect(appState.allowProxySwitching, isTrue);
      expect(appState.isQuitLocked, isFalse);
    });

    testWidgets(
        'AppSidebar and AppHeaderBar hide admin controls when restricted',
        (tester) async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      appState.updatePolicyStatus(const PolicyStatus(
        managed: true,
        isAdmin: false,
        isRestricted: true,
        policy: MachinePolicy(restrictStandardUsers: true),
      ));
      final mgr = _FakePolicyCoreManager(appState: appState);

      await tester.pumpWidget(
        _wrapApp(
          appState,
          SizedBox(
            width: 900,
            height: 640,
            child: Row(
              children: [
                AppSidebar(
                  tabs: const [
                    AppSidebarTab(glyph: LuxGlyph.proxies, label: 'Proxies'),
                    AppSidebarTab(glyph: LuxGlyph.rules, label: 'Rules'),
                    AppSidebarTab(glyph: LuxGlyph.settings, label: 'Settings'),
                  ],
                  selectedIndex: 0,
                  onSelected: (_) {},
                  coreManager: mgr,
                  onOpenCommandPalette: () {},
                ),
                Expanded(
                  child: Column(
                    children: [
                      AppHeaderBar(
                        coreManager: mgr,
                        urlStr: 'http://127.0.0.1:1',
                        curProxyInfo: 'Office',
                        onCurProxyInfoChange: (_) {},
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Sidebar hides Rules, Settings, mode switcher, Simple/Advanced pill,
      // command palette trigger, and update pill; shows read-only mode chip.
      expect(find.byKey(const Key('sidebar-tab-proxies')), findsOneWidget);
      expect(find.byKey(const Key('sidebar-tab-rules')), findsNothing);
      expect(find.byKey(const Key('sidebar-tab-settings')), findsNothing);
      expect(find.byKey(const Key('sidebar-interface-mode')), findsNothing);
      expect(find.byKey(const Key('sidebar-mode-switcher')), findsNothing);
      expect(find.byKey(const Key('sidebar-mode-readonly-chip')), findsOneWidget);
      expect(find.byKey(const Key('sidebar-command-palette-trigger')),
          findsNothing);
      expect(find.byKey(const Key('sidebar-update-pill')), findsNothing);

      // Header hides Add Proxy button.
      expect(find.byKey(const Key('header-add-proxy-button')), findsNothing);
    });

    testWidgets(
        'ProxiesPage shows managed banner, hides admin actions, and enforces allowProxySwitching',
        (tester) async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      appState.updatePolicyStatus(const PolicyStatus(
        managed: true,
        isAdmin: false,
        isRestricted: true,
        policy: MachinePolicy(
          restrictStandardUsers: true,
          allowProxySwitching: false,
        ),
      ));
      final p1 = {
        'id': 'p1',
        'name': 'Office HTTP',
        'type': 'http',
        'server': 'proxy1.local',
        'port': 8080,
      };
      final p2 = {
        'id': 'p2',
        'name': 'Backup SOCKS',
        'type': 'socks5',
        'server': 'proxy2.local',
        'port': 1080,
      };
      final mgr = _FakePolicyCoreManager(
        appState: appState,
        proxies: [ProxyItem.fromJson(p1), ProxyItem.fromJson(p2)],
        selectedId: 'p1',
        rawDetails: {'p1': p1, 'p2': p2},
      );

      await tester.pumpWidget(
        _wrapApp(
          appState,
          SizedBox(
            width: 900,
            height: 640,
            child: ProxiesPage(
              coreManager: mgr,
              curProxyInfo: 'Office HTTP',
              dashboardUrl: 'http://127.0.0.1:1',
              onCurProxyInfoChange: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('proxies-managed-banner')), findsOneWidget);
      expect(find.byKey(const Key('proxies-autoswitch-menu')), findsNothing);
      expect(find.byKey(const Key('proxies-detect-button')), findsNothing);
      expect(find.byType(ProxyItemActionMenu), findsNothing);
      expect(find.byKey(const Key('restricted-credentials-button-p1')),
          findsOneWidget);
      expect(find.byKey(const Key('restricted-credentials-button-p2')),
          findsOneWidget);

      // With allowProxySwitching: false, tapping the second row must not switch.
      await tester.tap(find.text('Backup SOCKS'));
      await tester.pumpAndSettle();
      expect(mgr.selectProxyCalls, 0);
    });

    testWidgets('showLuxCommandPalette refuses to open when restricted',
        (tester) async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      appState.updatePolicyStatus(const PolicyStatus(
        managed: true,
        isAdmin: false,
        isRestricted: true,
        policy: MachinePolicy(restrictStandardUsers: true),
      ));
      final mgr = _FakePolicyCoreManager(appState: appState);

      await tester.pumpWidget(
        _wrapApp(
          appState,
          Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => showLuxCommandPalette(
                ctx,
                coreManager: mgr,
                onNavigate: (_, {String? settingsFilter}) {},
              ),
              child: const Text('Open Palette'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open Palette'));
      await tester.pumpAndSettle();
      expect(find.byType(LuxCommandPaletteDialog), findsNothing);
    });
  });

  group('Windows setup.iss All-Users installer checks', () {
    test('uses admin privileges override, UsePreviousPrivileges, ACLs, and HKLM Run',
        () {
      final iss = File('windows/packaging/exe/setup.iss').readAsStringSync();
      expect(iss.contains('PrivilegesRequired=admin'), isTrue);
      expect(
          iss.contains('PrivilegesRequiredOverridesAllowed=dialog commandline'),
          isTrue);
      expect(iss.contains('UsePreviousPrivileges=no'), isTrue);
      expect(iss.contains('UsePreviousPrivileges=yes'), isFalse);
      expect(
          iss.contains(
              r"Software\Microsoft\Windows\CurrentVersion\Uninstall\{80DF132E-434A-4DAB-9BC8-48A79C8383B9}_is1"),
          isTrue);
      expect(iss.contains('RegDeleteKeyIncludingSubkeys('), isTrue);
      expect(iss.contains(r'C:\ProgramData\Lux'), isTrue);
      expect(iss.contains(r'C:\ProgramData\LuxService\private'), isTrue);
      expect(iss.contains('IsAdminInstallMode()'), isTrue);
      expect(iss.contains('HKLM'), isTrue);
      expect(iss.contains(r'\lux.exe" launch_from_startup'), isTrue);
      expect(iss.contains(r"RegDeleteValue(HKLM, 'Software\Microsoft\Windows\CurrentVersion\Run', 'Lux');"),
          isTrue);

      // Verify Pascal begin/end balance inside [Code] section (ignoring comments/strings).
      final codeSection = iss.split('[Code]').last;
      final stripped = codeSection
          .replaceAll(RegExp(r'//.*'), '')
          .replaceAll(RegExp(r'\(\*[\s\S]*?\*\)'), '')
          .replaceAll(RegExp(r"'([^']|'')*'"), "''");
      final begins = RegExp(r'\bbegin\b', caseSensitive: false)
          .allMatches(stripped)
          .length;
      final ends = RegExp(r'\bend\b', caseSensitive: false)
          .allMatches(stripped)
          .length;
      expect(begins, equals(ends),
          reason: 'Pascal begin ($begins) and end ($ends) counts must match');
    });
  });
}
