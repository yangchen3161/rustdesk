import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_home_view.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_macos_service_health.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _wrapHome(Widget child, {Size size = const Size(860, 600)}) {
  return MaterialApp(
    themeAnimationDuration: Duration.zero,
    theme: ThemeData(brightness: Brightness.light),
    home: Scaffold(
      body: SizedBox(
        width: size.width,
        height: size.height,
        child: child,
      ),
    ),
  );
}

void main() {
  setUp(() {
    kapiTranslateOverride = (key) => key;
  });

  tearDown(() {
    kapiTranslateOverride = null;
  });

  group('extractMacPlistExecutable', () {
    test('extracts ProgramArguments[0] and decodes XML entities', () {
      const plist = '''
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.carriez.RustDesk_server</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/Kapi &amp; Desk.app/Contents/MacOS/RustDesk</string>
    <string>--server</string>
  </array>
</dict>
</plist>
''';
      expect(
        extractMacPlistExecutable(plist),
        '/Applications/Kapi & Desk.app/Contents/MacOS/RustDesk',
      );
    });

    test('accepts a standalone Program and rejects relative paths', () {
      const programPlist = '''
<plist><dict>
  <key>Program</key>
  <string>/Applications/RustDesk.app/Contents/MacOS/RustDesk</string>
</dict></plist>
''';
      expect(
        extractMacPlistExecutable(programPlist),
        '/Applications/RustDesk.app/Contents/MacOS/RustDesk',
      );

      const relativePlist = '''
<plist><dict>
  <key>ProgramArguments</key>
  <array><string>RustDesk</string></array>
</dict></plist>
''';
      expect(extractMacPlistExecutable(relativePlist), isNull);
    });

    test('only falls back to argv[0] when Program is absent', () {
      String? extract(String entry) => extractMacPlistExecutable(
            '<plist><dict><!-- <key>Program</key><string>/ignored</string> -->'
            '<key>ProgramArguments</key><array><string>/argv0</string></array>'
            '$entry</dict></plist>',
          );
      expect(extract(''), '/argv0');
      expect(extract('<key>Program</key><string>/server</string>'), '/server');
      expect(extract('<key>Program</key><string>relative</string>'), isNull);
      expect(extract('<key>Program</key><true/>'), isNull);
      expect(extract('<key>Program</key>'), isNull);
    });

    test('uses the last root value and requires a closed dictionary', () {
      const entries = '<dict><key>Program</key><string>/old</string>'
          '<key>Program</key ><string >/new</string >';
      expect(extractMacPlistExecutable('$entries</dict >'), '/new');
      expect(extractMacPlistExecutable(entries), isNull);
    });
  });

  group('inspectKapiMacDaemonState', () {
    const legacyPlistXml = '''
<plist><dict>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/RustDesk.app/Contents/MacOS/RustDesk</string>
    <string>--server</string>
  </array>
</dict></plist>
''';

    const trashedPlistXml = '''
<plist><dict>
  <key>ProgramArguments</key>
  <array>
    <string>/Users/alice/.Trash/RustDesk.app/Contents/MacOS/RustDesk</string>
    <string>--server</string>
  </array>
</dict></plist>
''';

    test('returns healthy immediately when daemonInstalled is true', () {
      expect(
        inspectKapiMacDaemonState(
          daemonInstalled: true,
          currentAppBundlePath: '/Applications/KapiDesk.app',
          fileExists: (_) => false,
          readFile: (_) => null,
        ),
        KapiMacDaemonState.healthy,
      );
    });

    test('returns notInstalled when neither system plist exists', () {
      expect(
        inspectKapiMacDaemonState(
          daemonInstalled: false,
          currentAppBundlePath: '/Applications/KapiDesk.app',
          fileExists: (_) => false,
          readFile: (_) => null,
        ),
        KapiMacDaemonState.notInstalled,
      );
    });

    test('returns legacyTarget when plist points to existing RustDesk.app', () {
      final existing = <String>{
        kMacLaunchAgentPlistPath,
        '/Applications/RustDesk.app/Contents/MacOS/RustDesk',
      };
      expect(
        inspectKapiMacDaemonState(
          daemonInstalled: false,
          currentAppBundlePath: '/Applications/KapiDesk.app',
          fileExists: existing.contains,
          readFile: (path) =>
              path == kMacLaunchAgentPlistPath ? legacyPlistXml : null,
        ),
        KapiMacDaemonState.legacyTarget,
      );
    });

    test(
        'returns brokenOrTrashedTarget when plist points to deleted or trashed RustDesk.app',
        () {
      // Case 1: old RustDesk.app was deleted from /Applications (plist target missing).
      expect(
        inspectKapiMacDaemonState(
          daemonInstalled: false,
          currentAppBundlePath: '/Applications/KapiDesk.app',
          fileExists: (path) => path == kMacLaunchAgentPlistPath,
          readFile: (path) =>
              path == kMacLaunchAgentPlistPath ? legacyPlistXml : null,
        ),
        KapiMacDaemonState.brokenOrTrashedTarget,
      );

      // Case 2: plist target lives under /.Trash/ even if file still exists in Trash.
      expect(
        inspectKapiMacDaemonState(
          daemonInstalled: false,
          currentAppBundlePath: '/Applications/KapiDesk.app',
          fileExists: (_) => true,
          readFile: (path) =>
              path == kMacLaunchAgentPlistPath ? trashedPlistXml : null,
        ),
        KapiMacDaemonState.brokenOrTrashedTarget,
      );
    });
  });

  group('macOS server and Phase 2 launchd targets', () {
    const bundle = '/Applications/KapiDesk.app';
    const bin = '$bundle/Contents/MacOS';
    const agentMach = 'work.kapi.kapidesk.agent';
    const daemonMach = 'work.kapi.kapidesk.daemon';

    String plist(String path, String mach,
            {String? program, String value = '<true/>', String before = ''}) =>
        '<plist><dict>'
        '${program == null ? '' : '<key>Program</key><string>$program</string>'}'
        '<key>ProgramArguments</key><array><string>$path</string></array>'
        '<key>MachServices</key><dict>$before<key>$mach</key>$value'
        '</dict></dict></plist>';

    final files = <String, String>{};
    setUp(() {
      files
        ..clear()
        ..addAll({
          '$bin/kapidesk-server': 'bin',
          '$bin/kapidesk-daemon': 'bin',
          kMacLaunchAgentPlistPath: plist('$bin/kapidesk-server', agentMach),
          kMacLaunchDaemonPlistPath: plist('$bin/kapidesk-daemon', daemonMach),
        });
    });

    KapiMacDaemonState inspect({bool installed = false}) =>
        inspectKapiMacDaemonState(
          daemonInstalled: installed,
          currentAppBundlePath: '  $bundle///  ',
          fileExists: files.containsKey,
          readFile: (path) => files[path],
        );

    test(
        'valid server plists defer to the installed flag, even with an old agent',
        () {
      expect(inspect(), KapiMacDaemonState.notInstalled);
      expect(inspect().isLegacyOrBroken, isFalse);
      expect(inspect(installed: true), KapiMacDaemonState.healthy);
      files['$bin/kapidesk-agent'] = 'bin';
      expect(inspect(), KapiMacDaemonState.notInstalled);
      files.remove(kMacLaunchDaemonPlistPath);
      expect(inspect(), KapiMacDaemonState.notInstalled);
    });

    test('launchd Program decides the target even when argv[0] disagrees', () {
      files[kMacLaunchAgentPlistPath] = plist('$bin/kapidesk-server', agentMach,
          program: '$bin/kapidesk-agent');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      files[kMacLaunchAgentPlistPath] = plist('$bin/kapidesk-agent', agentMach,
          program: '$bin/kapidesk-server');
      expect(inspect(), KapiMacDaemonState.notInstalled);
    });

    test('EnvironmentVariables.Program cannot override the job argv[0]', () {
      const xml = '<plist><dict><key>EnvironmentVariables</key><dict>'
          '<key>Program</key><string>$bin/kapidesk-server</string></dict>'
          '<key>ProgramArguments</key><array>'
          '<string>$bin/kapidesk-agent</string></array>'
          '<key>MachServices</key><dict><key>$agentMach</key><true/></dict>'
          '</dict></plist>';
      files[kMacLaunchAgentPlistPath] = xml;
      expect(extractMacPlistExecutable(xml), '$bin/kapidesk-agent');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
    });

    test('LaunchEvents cannot enable or disable the job MachServices', () {
      const enabled =
          '<key>MachServices</key><dict><key>$agentMach</key><true/></dict>';
      final disabled = enabled.replaceFirst('<true/>', '<false />');
      KapiMacDaemonState check(String event, String job) {
        files[kMacLaunchAgentPlistPath] = '<plist><dict>'
            '<key>LaunchEvents</key><dict><key>example.event</key>'
            '<dict>$event</dict></dict>'
            '<key>Program</key><string>$bin/kapidesk-server</string>'
            '$job</dict></plist>';
        return inspect();
      }

      expect(check(disabled, enabled), KapiMacDaemonState.notInstalled);
      expect(check(enabled, disabled), KapiMacDaemonState.legacyTarget);
      expect(check(enabled, ''), KapiMacDaemonState.legacyTarget);
      expect(check(enabled, enabled.replaceFirst('</dict>', '')),
          KapiMacDaemonState.legacyTarget);
    });

    test('accepts plist tag whitespace, attributes and empty dictionaries', () {
      for (final value in [
        '<true />',
        '<dict />',
        '<dict xml:space="preserve"></dict >',
      ]) {
        files[kMacLaunchAgentPlistPath] = '<plist><dict xml:space="preserve">'
            '<key xml:space="preserve">ProgramArguments</key >'
            '<array xml:space="preserve">'
            '<string >$bin/kapidesk-server</string ></array>'
            '<key>MachServices</key><dict xml:space="preserve">'
            '<key>other</key><dict /><key xml:space="preserve">$agentMach</key >'
            '$value</dict ></dict ></plist>';
        expect(inspect(), KapiMacDaemonState.notInstalled, reason: value);
      }
    });

    test('old agent plist is legacy whether the agent was removed or retained',
        () {
      files[kMacLaunchAgentPlistPath] = plist('$bin/kapidesk-agent', agentMach);
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      files['$bin/kapidesk-agent'] = 'bin';
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      expect(inspect(installed: true), KapiMacDaemonState.healthy);
      files[kMacLaunchDaemonPlistPath] = plist('$bin/missing', daemonMach);
      expect(inspect(), KapiMacDaemonState.brokenOrTrashedTarget);
    });

    test('removed RustDesk and service targets in this bundle are legacy', () {
      files[kMacLaunchAgentPlistPath] = plist('$bin/RustDesk', agentMach);
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      files[kMacLaunchAgentPlistPath] =
          plist('$bin/kapidesk-server', agentMach);
      files[kMacLaunchDaemonPlistPath] = plist('$bin/service', daemonMach);
      expect(inspect(), KapiMacDaemonState.legacyTarget);
    });

    test('requires exact keys inside the MachServices dictionary', () {
      files[kMacLaunchAgentPlistPath] =
          plist('$bin/kapidesk-server', '$agentMach.old');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      files[kMacLaunchAgentPlistPath] =
          plist('$bin/kapidesk-server', agentMach);
      files[kMacLaunchDaemonPlistPath] =
          plist('$bin/kapidesk-daemon', '$daemonMach.old');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      files[kMacLaunchDaemonPlistPath] = plist('$bin/kapidesk-daemon', 'other')
          .replaceFirst('</dict>', '</dict><key>$daemonMach</key><true/>');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
    });

    test('disabled agent and daemon MachServices are legacy', () {
      files[kMacLaunchAgentPlistPath] =
          plist('$bin/kapidesk-server', agentMach, value: '<false/>');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      files[kMacLaunchAgentPlistPath] =
          plist('$bin/kapidesk-server', agentMach);
      files[kMacLaunchDaemonPlistPath] =
          plist('$bin/kapidesk-daemon', daemonMach, value: '<false/>');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
    });

    test('accepts services following or using nested option dictionaries', () {
      files[kMacLaunchAgentPlistPath] = plist('$bin/kapidesk-server', agentMach,
          before: '<key>other</key><dict><key>HideUntilCheckIn</key>'
              '<true/></dict>');
      expect(inspect(), KapiMacDaemonState.notInstalled);
      for (final options in [
        '<dict><key>ResetAtClose</key><true/></dict>',
        '<dict/>',
      ]) {
        files[kMacLaunchAgentPlistPath] =
            plist('$bin/kapidesk-server', agentMach, value: options);
        expect(inspect(), KapiMacDaemonState.notInstalled, reason: options);
      }
    });

    test('requires an enabled direct child of MachServices', () {
      files[kMacLaunchAgentPlistPath] = plist('$bin/kapidesk-server', 'other',
          value: '<dict><key>$agentMach</key><true/></dict>');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      for (final value in ['', '<string>true</string>', '<!-- <true/> -->']) {
        files[kMacLaunchAgentPlistPath] =
            plist('$bin/kapidesk-server', agentMach, value: value);
        expect(inspect(), KapiMacDaemonState.legacyTarget, reason: value);
      }
    });

    test('trims and decodes the MachService key, ignoring XML comments', () {
      files[kMacLaunchAgentPlistPath] = plist(
          '$bin/kapidesk-server', ' work&#46;kapi.kapidesk.agent ',
          before: '<!-- <key>$agentMach</key><false/></dict> -->');
      expect(inspect(), KapiMacDaemonState.notInstalled);
    });

    test('server requires the exact server executable and agent MachService',
        () {
      for (final path in [
        '$bin/RustDesk',
        '$bundle/Old.app/Contents/MacOS/kapidesk-server',
        '/Applications/Other.app/Contents/MacOS/kapidesk-server',
      ]) {
        files[path] = 'bin';
        files[kMacLaunchAgentPlistPath] = plist(path, agentMach);
        expect(inspect(), KapiMacDaemonState.legacyTarget, reason: path);
      }
      files[kMacLaunchAgentPlistPath] = plist('$bin/kapidesk-server', '');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
    });

    test('server rejects service and a daemon missing its MachService', () {
      files['$bin/service'] = 'bin';
      files[kMacLaunchDaemonPlistPath] = plist('$bin/service', daemonMach);
      expect(inspect(), KapiMacDaemonState.legacyTarget);
      files[kMacLaunchDaemonPlistPath] = plist('$bin/kapidesk-daemon', '');
      expect(inspect(), KapiMacDaemonState.legacyTarget);
    });

    test('Phase 2 accepts the matching agent but still rejects RustDesk', () {
      files.remove('$bin/kapidesk-server');
      files['$bin/kapidesk-agent'] = 'bin';
      files[kMacLaunchAgentPlistPath] = plist('$bin/kapidesk-agent', agentMach);
      expect(inspect(), KapiMacDaemonState.notInstalled);
      files['$bin/RustDesk'] = 'bin';
      files[kMacLaunchAgentPlistPath] = plist('$bin/RustDesk', agentMach);
      expect(inspect(), KapiMacDaemonState.legacyTarget);
    });
  });

  group('KapiMacServerKickstartController', () {
    test('persists pending flag across Quit & Reopen and kickstarts once when idle',
        () async {
      var persistedFlag = '';
      var kickstartCalls = 0;

      // Session 1: Screen Recording missing -> marks persisted flag, no kickstart.
      final beforeReopen = KapiMacServerKickstartController(
        readFlag: () => persistedFlag,
        writeFlag: (v) async => persistedFlag = v,
        runKickstart: () async {
          kickstartCalls++;
          return true;
        },
      );
      final fired1 = await beforeReopen.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: true,
        screenRecordingGranted: false,
        activeVideoConnCount: 0,
      );
      expect(fired1, isFalse);
      expect(persistedFlag, 'Y');
      expect(kickstartCalls, 0);

      // Session 2 (simulated macOS "Quit & Reopen"): new controller reads persisted 'Y'.
      final afterReopen = KapiMacServerKickstartController(
        readFlag: () => persistedFlag,
        writeFlag: (v) async => persistedFlag = v,
        runKickstart: () async {
          kickstartCalls++;
          return true;
        },
      );

      // Deferred before initial connect status poll completes (so activeVideoConnCount=0
      // during initState never kicks an already-connected incoming session).
      final firedBeforePoll = await afterReopen.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: true,
        screenRecordingGranted: true,
        activeVideoConnCount: 0,
        connectStatusReady: false,
      );
      expect(firedBeforePoll, isFalse);
      expect(persistedFlag, 'Y');
      expect(kickstartCalls, 0);

      // Deferred while an active incoming session is connected.
      final firedWhileBusy = await afterReopen.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: true,
        screenRecordingGranted: true,
        activeVideoConnCount: 1,
        connectStatusReady: true,
      );
      expect(firedWhileBusy, isFalse);
      expect(persistedFlag, 'Y');
      expect(kickstartCalls, 0);

      // Deferred while daemon is not yet switched/installed.
      final firedWithoutDaemon = await afterReopen.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: false,
        screenRecordingGranted: true,
        activeVideoConnCount: 0,
      );
      expect(firedWithoutDaemon, isFalse);
      expect(persistedFlag, 'Y');
      expect(kickstartCalls, 0);

      // Fires once when granted + daemon installed + idle, and clears flag.
      final firedWhenIdle = await afterReopen.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: true,
        screenRecordingGranted: true,
        activeVideoConnCount: 0,
      );
      expect(firedWhenIdle, isTrue);
      expect(persistedFlag, '');
      expect(kickstartCalls, 1);

      // Subsequent ticks do not re-trigger kickstart.
      final firedAgain = await afterReopen.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: true,
        screenRecordingGranted: true,
        activeVideoConnCount: 0,
      );
      expect(firedAgain, isFalse);
      expect(kickstartCalls, 1);
    });

    test('enforces single-flight guard and ignores non-macOS', () async {
      var persistedFlag = 'Y';
      var kickstartCalls = 0;
      final completer = Completer<bool>();
      final controller = KapiMacServerKickstartController(
        readFlag: () => persistedFlag,
        writeFlag: (v) async => persistedFlag = v,
        runKickstart: () {
          kickstartCalls++;
          return completer.future;
        },
      );

      // Non-macOS is a no-op and does not clear the flag.
      expect(
        await controller.maybeKickstartAfterGrant(
          isMacOs: false,
          daemonInstalled: true,
          screenRecordingGranted: true,
          activeVideoConnCount: 0,
        ),
        isFalse,
      );
      expect(persistedFlag, 'Y');

      final first = controller.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: true,
        screenRecordingGranted: true,
        activeVideoConnCount: 0,
      );
      final second = controller.maybeKickstartAfterGrant(
        isMacOs: true,
        daemonInstalled: true,
        screenRecordingGranted: true,
        activeVideoConnCount: 0,
      );
      expect(await second, isFalse);
      completer.complete(true);
      expect(await first, isTrue);
      expect(kickstartCalls, 1);
    });

    test('clearPendingFlag prevents racing with a freshly switched daemon',
        () async {
      var persistedFlag = 'Y';
      var kickstartCalls = 0;
      final controller = KapiMacServerKickstartController(
        readFlag: () => persistedFlag,
        writeFlag: (v) async => persistedFlag = v,
        runKickstart: () async {
          kickstartCalls++;
          return true;
        },
      );

      await controller.clearPendingFlag();
      expect(persistedFlag, '');
      expect(
        await controller.maybeKickstartAfterGrant(
          isMacOs: true,
          daemonInstalled: true,
          screenRecordingGranted: true,
          activeVideoConnCount: 0,
          connectStatusReady: true,
        ),
        isFalse,
      );
      expect(kickstartCalls, 0);
    });
  });

  group('KapiDesktopHomeContent macOS migration & permission states', () {
    testWidgets(
      'shows top legacy switch banner, honest header status, and avoids duplicate daemon strip',
      (tester) async {
        final idController = IDTextEditingController();
        addTearDown(idController.dispose);
        var switchTapped = false;

        await tester.pumpWidget(
          _wrapHome(
            KapiDesktopHomeContent(
              serverId: '360934354',
              password: 'abcdef',
              showOneTimePassword: true,
              passwordVisible: false,
              isIncomingOnly: false,
              isOutgoingOnly: false,
              disableSettings: false,
              serviceStopped: false,
              serviceStatus: SvcStatus.ready,
              systemError: '',
              legacyDaemonState: KapiMacDaemonState.brokenOrTrashedTarget,
              onSwitchLegacyDaemon: () => switchTapped = true,
              systemPermissions: [
                KapiSystemPermissionItem(
                  id: 'screen',
                  label: 'Screen Recording',
                  granted: true,
                  actionLabel: 'Configure',
                  onAction: () {},
                ),
                KapiSystemPermissionItem(
                  id: 'daemon',
                  label: 'System Daemon (Switch)',
                  granted: false,
                  actionLabel: 'Switch',
                  onAction: () => switchTapped = true,
                ),
              ],
              idController: idController,
              onCopyId: () {},
              onCopyPassword: () {},
              onTogglePasswordVisible: () {},
              onRefreshPassword: () {},
              onOpenSettings: () {},
              onOpenSafetySettings: () {},
              onStartService: () {},
              onConnect: (_, __) {},
            ),
          ),
        );

        expect(find.byKey(const Key('kapi_home_legacy_daemon_strip')),
            findsOneWidget);
        // Only daemon was missing, so compact permission strip is suppressed to avoid duplication.
        expect(find.byKey(const Key('kapi_home_perm_strip')), findsNothing);
        // Header badge must NOT claim "Ready" while legacy daemon is broken.
        expect(find.text('Switch Service'), findsWidgets);

        await tester.tap(find.byKey(const Key('kapi_home_switch_daemon_btn')));
        expect(switchTapped, isTrue);
      },
    );

    testWidgets(
      'keeps non-daemon missing permissions strip alongside legacy banner without duplicating daemon',
      (tester) async {
        final idController = IDTextEditingController();
        addTearDown(idController.dispose);

        await tester.pumpWidget(
          _wrapHome(
            KapiDesktopHomeContent(
              serverId: '360934354',
              password: 'abcdef',
              showOneTimePassword: true,
              passwordVisible: false,
              isIncomingOnly: false,
              isOutgoingOnly: false,
              disableSettings: false,
              serviceStopped: false,
              serviceStatus: SvcStatus.ready,
              systemError: '',
              legacyDaemonState: KapiMacDaemonState.legacyTarget,
              onSwitchLegacyDaemon: () {},
              systemPermissions: [
                KapiSystemPermissionItem(
                  id: 'screen',
                  label: 'Screen Recording',
                  granted: false,
                  actionLabel: 'Configure',
                  onAction: () {},
                ),
                KapiSystemPermissionItem(
                  id: 'daemon',
                  label: 'System Daemon (Switch)',
                  granted: false,
                  actionLabel: 'Switch',
                  onAction: () {},
                ),
              ],
              idController: idController,
              onCopyId: () {},
              onCopyPassword: () {},
              onTogglePasswordVisible: () {},
              onRefreshPassword: () {},
              onOpenSettings: () {},
              onOpenSafetySettings: () {},
              onStartService: () {},
              onConnect: (_, __) {},
            ),
          ),
        );

        expect(find.byKey(const Key('kapi_home_legacy_daemon_strip')),
            findsOneWidget);
        expect(find.byKey(const Key('kapi_home_perm_strip')), findsOneWidget);
        expect(
          find.text('Missing 1 permissions (Screen Recording)'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'header badge reports Screen Perm Needed when daemon is healthy but screen recording is missing',
      (tester) async {
        final idController = IDTextEditingController();
        addTearDown(idController.dispose);

        await tester.pumpWidget(
          _wrapHome(
            KapiDesktopHomeContent(
              serverId: '360934354',
              password: 'abcdef',
              showOneTimePassword: true,
              passwordVisible: false,
              isIncomingOnly: false,
              isOutgoingOnly: false,
              disableSettings: false,
              serviceStopped: false,
              serviceStatus: SvcStatus.ready,
              systemError: '',
              legacyDaemonState: KapiMacDaemonState.healthy,
              systemPermissions: [
                KapiSystemPermissionItem(
                  id: 'screen',
                  label: 'Screen Recording',
                  granted: false,
                  actionLabel: 'Configure',
                  onAction: () {},
                ),
              ],
              idController: idController,
              onCopyId: () {},
              onCopyPassword: () {},
              onTogglePasswordVisible: () {},
              onRefreshPassword: () {},
              onOpenSettings: () {},
              onOpenSafetySettings: () {},
              onStartService: () {},
              onConnect: (_, __) {},
            ),
          ),
        );

        expect(find.byKey(const Key('kapi_home_legacy_daemon_strip')),
            findsNothing);
        expect(find.text('Screen Perm Needed'), findsOneWidget);
      },
    );
  });
}
