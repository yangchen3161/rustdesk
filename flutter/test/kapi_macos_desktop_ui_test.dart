import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/kapi_brand_logo.dart';
import 'package:flutter_hbb/common/widgets/kapi_pure_sso_dialog.dart';
import 'package:flutter_hbb/common/widgets/kapi_takeover_ui.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_home_view.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_server_card.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_sso_login.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _wrapTheme(
  Widget child, {
  Brightness brightness = Brightness.light,
  Size size = const Size(800, 600),
}) {
  return MaterialApp(
    themeAnimationDuration: Duration.zero,
    theme: ThemeData(brightness: brightness),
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
    kapiMacDesktopUiOverride = null;
    kapiTranslateOverride = null;
  });

  group('KapiDesktopUiConfig', () {
    test('supports explicit feature-flag override', () {
      kapiMacDesktopUiOverride = true;
      expect(shouldUseKapiMacDesktopUi(), isTrue);
      kapiMacDesktopUiOverride = false;
      expect(shouldUseKapiMacDesktopUi(), isFalse);
    });

    test('resolves KapiDesk display brand and rewrites RustDesk prompts', () {
      expect(resolveKapiMacBrandName(null), 'KapiDesk');
      expect(resolveKapiMacBrandName(''), 'KapiDesk');
      expect(resolveKapiMacBrandName('RustDesk'), 'KapiDesk');
      expect(resolveKapiMacBrandName('rustdesk'), 'KapiDesk');
      expect(resolveKapiMacBrandName('AcmeDesk'), 'AcmeDesk');

      expect(
        kapiBrandizeText('请给予 RustDesk "屏幕录制" 权限。'),
        '请给予 KapiDesk "屏幕录制" 权限。',
      );
      expect(
        kapiBrandizeText('Grant RustDesk "Accessibility"', brandName: 'AcmeDesk'),
        'Grant AcmeDesk "Accessibility"',
      );

      expect(
        resolveKapiAppBundlePath('/Applications/KapiDesk.app/Contents/MacOS/RustDesk'),
        '/Applications/KapiDesk.app',
      );
      expect(resolveKapiAppBundlePath('/usr/local/bin/rustdesk'), isNull);
      expect(
        isKapiAppInApplications('/Applications/KapiDesk.app/Contents/MacOS/RustDesk'),
        isTrue,
      );
      expect(
        isKapiAppInApplications(
          '/Users/alice/Applications/KapiDesk.app/Contents/MacOS/RustDesk',
          homeDir: '/Users/alice',
        ),
        isTrue,
      );
      expect(
        isKapiAppInApplications('/Volumes/KapiDesk 1.5.3/KapiDesk.app/Contents/MacOS/RustDesk'),
        isFalse,
      );
      expect(
        isKapiAppInApplications(
          '/private/var/folders/xx/AppTranslocation/ABC/d/KapiDesk.app/Contents/MacOS/RustDesk',
        ),
        isFalse,
      );
    });

    testWidgets('resolves Light and Dark palettes from Theme brightness',
        (tester) async {
      late KapiDesktopPalette lightPalette;
      late KapiDesktopPalette darkPalette;

      await tester.pumpWidget(
        MaterialApp(
          themeAnimationDuration: Duration.zero,
          theme: ThemeData(brightness: Brightness.light),
          home: Builder(builder: (ctx) {
            lightPalette = KapiDesktopPalette.of(ctx);
            return const SizedBox();
          }),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          themeAnimationDuration: Duration.zero,
          theme: ThemeData(brightness: Brightness.dark),
          home: Builder(builder: (ctx) {
            darkPalette = KapiDesktopPalette.of(ctx);
            return const SizedBox();
          }),
        ),
      );
      await tester.pumpAndSettle();

      expect(lightPalette.windowBg, KapiDesktopPalette.light.windowBg);
      expect(darkPalette.windowBg, KapiDesktopPalette.dark.windowBg);
      expect(lightPalette.surface, isNot(equals(darkPalette.surface)));
    });
  });

  group('KapiDesktopHomeContent', () {
    testWidgets(
        'renders main window in Light and Dark themes, copies password, and supports Request approval',
        (tester) async {
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);

      var copiedId = false;
      var copiedPwd = false;
      var toggledPwd = false;
      var refreshedPwd = false;
      var openedSettings = false;
      var openedSafety = false;
      String? connectedId;
      KapiConnectRequest? connectedReq;

      Widget buildHome({
        Brightness brightness = Brightness.light,
        bool passwordVisible = false,
      }) {
        return _wrapTheme(
          KapiDesktopHomeContent(
            brandName: 'CustomDesk',
            serverId: '360 934 354',
            password: 'ab12cd',
            showOneTimePassword: true,
            passwordVisible: passwordVisible,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            systemPermissions: const [],
            peersSection: const Center(child: Text('EmbeddedPeerTabPage')),
            idController: idController,
            onCopyId: () => copiedId = true,
            onCopyPassword: () => copiedPwd = true,
            onTogglePasswordVisible: () => toggledPwd = true,
            onRefreshPassword: () => refreshedPwd = true,
            onOpenSettings: () => openedSettings = true,
            onOpenSafetySettings: () => openedSafety = true,
            onStartService: () {},
            onConnect: (id, req) {
              connectedId = id;
              connectedReq = req;
            },
          ),
          brightness: brightness,
        );
      }

      await tester.pumpWidget(buildHome(passwordVisible: false));
      expect(find.text('CustomDesk'), findsOneWidget);
      // Clean UU layout hides 9-digit device IDs from home/sidebar until Assist (`临时协助`) is opened.
      expect(find.text('360 934 354'), findsNothing);
      expect(find.byKey(const Key('kapi_home_sidebar_copy_id_btn')), findsNothing);
      expect(find.byKey(const Key('kapi_home_remote_id_input')), findsNothing);
      expect(find.text('EmbeddedPeerTabPage'), findsOneWidget);

      // Switch to Assist & Local Host (`临时协助（设备码）`) view via left sidebar nav.
      await tester.tap(find.byKey(const Key('kapi_home_nav_host')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_home_local_host_view')), findsOneWidget);
      expect(find.text('360 934 354'), findsOneWidget);
      expect(find.text('••••••'), findsOneWidget);

      // Empty remote ID connect is a no-op.
      await tester.tap(find.byKey(const Key('kapi_home_connect_btn')));
      expect(connectedId, isNull);

      await tester.enterText(
        find.byKey(const Key('kapi_home_remote_id_input')),
        '1205241953',
      );
      await tester.tap(find.byKey(const Key('kapi_home_connect_btn')));
      expect(connectedId, '1205241953');
      expect(connectedReq?.mode, KapiConnectMode.remote);
      expect(connectedReq?.requestApproval, isFalse);

      // Simplified remote control bar has no connect-mode dropdown arrow.
      expect(find.byKey(const Key('kapi_home_connect_mode_btn')), findsNothing);

      await tester.tap(find.byKey(const Key('kapi_home_copy_id_btn')));
      expect(copiedId, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_copy_pwd_btn')));
      expect(copiedPwd, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_toggle_pwd_btn')));
      expect(toggledPwd, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_refresh_pwd_btn')));
      expect(refreshedPwd, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_edit_pwd_btn')));
      expect(openedSafety, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_sidebar_settings_btn')));
      expect(openedSettings, isTrue);

      // Revealed password + Dark theme renders cleanly with zero overflow.
      await tester.pumpWidget(
        buildHome(brightness: Brightness.dark, passwordVisible: true),
      );
      expect(find.text('ab12cd'), findsOneWidget);
    });

    testWidgets(
        'displays clear access states for permanent-only, manual-approval, and both password modes',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Configure' ? '配置' : key;
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);

      Widget buildAccess({
        required String approveMode,
        required String verificationMethod,
        required bool permanentPasswordSet,
        bool showOneTime = true,
      }) {
        return _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: showOneTime ? 'ab12cd' : '-',
            showOneTimePassword: showOneTime,
            approveMode: approveMode,
            verificationMethod: verificationMethod,
            permanentPasswordSet: permanentPasswordSet,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            initialSection: KapiDesktopNavSection.localHost,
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
        );
      }

      // Permanent-only & configured: shows 固定密码 + 已设置 (never 一次性密码: -).
      await tester.pumpWidget(buildAccess(
        approveMode: 'password',
        verificationMethod: kUsePermanentPassword,
        permanentPasswordSet: true,
        showOneTime: false,
      ));
      expect(find.text('固定密码'), findsOneWidget);
      expect(find.text('已设置'), findsOneWidget);
      expect(find.text('一次性密码'), findsNothing);
      expect(find.byKey(const Key('kapi_home_password_value')), findsNothing);

      // Permanent-only & not set: shows 固定密码 + 未设置.
      await tester.pumpWidget(buildAccess(
        approveMode: 'password',
        verificationMethod: kUsePermanentPassword,
        permanentPasswordSet: false,
        showOneTime: false,
      ));
      expect(find.text('固定密码'), findsOneWidget);
      expect(find.text('未设置'), findsOneWidget);

      // Manual approval mode: shows 访问方式 + 手动批准.
      await tester.pumpWidget(buildAccess(
        approveMode: 'click',
        verificationMethod: kUseBothPasswords,
        permanentPasswordSet: false,
        showOneTime: false,
      ));
      expect(find.text('访问方式'), findsOneWidget);
      expect(find.text('手动批准'), findsOneWidget);

      // Both modes with permanent password configured: shows 一次性密码 + 固定密码已设置 pill.
      await tester.pumpWidget(buildAccess(
        approveMode: '',
        verificationMethod: kUseBothPasswords,
        permanentPasswordSet: true,
        showOneTime: true,
      ));
      expect(find.text('一次性密码'), findsOneWidget);
      expect(find.text('固定密码已设置'), findsOneWidget);
      expect(find.text('••••••'), findsOneWidget);
    });

    testWidgets(
        'renders preset password warning, update banner, and missing permission banner',
        (tester) async {
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);

      var permTriggered = false;
      var accTriggered = false;
      var inputTriggered = false;
      var openAppsTriggered = false;
      var revealAppTriggered = false;
      var updateTriggered = false;
      var changelogTriggered = false;
      var updateDismissed = false;

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: '-',
            showOneTimePassword: false,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            presetPasswordWarning: const Text('Security Alert'),
            updateNotice: KapiHomeUpdateNotice(
              label: 'New version 1.6.0',
              actionLabel: 'Update',
              onAction: () => updateTriggered = true,
              changelogLabel: 'Changelog',
              onOpenChangelog: () => changelogTriggered = true,
              onDismiss: () => updateDismissed = true,
            ),
            needsInstallInApplications: true,
            onOpenApplicationsGuide: () => openAppsTriggered = true,
            onRevealAppInFinder: () => revealAppTriggered = true,
            systemPermissions: [
              KapiSystemPermissionItem(
                id: 'screen',
                label: 'Screen Recording',
                granted: false,
                actionLabel: 'Configure',
                onAction: () => permTriggered = true,
              ),
              KapiSystemPermissionItem(
                id: 'acc',
                label: 'Accessibility',
                granted: false,
                actionLabel: 'Configure',
                onAction: () => accTriggered = true,
              ),
              KapiSystemPermissionItem(
                id: 'input',
                label: 'Input Monitoring',
                granted: false,
                actionLabel: 'Configure',
                onAction: () => inputTriggered = true,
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

      expect(find.text('Security Alert'), findsOneWidget);
      expect(find.byKey(const Key('kapi_home_install_apps_strip')), findsOneWidget);
      expect(find.byKey(const Key('kapi_home_perm_strip')), findsOneWidget);
      expect(
        find.text('Missing 3 permissions (Screen Recording / Accessibility / Input Monitoring)'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('kapi_home_update_strip')), findsOneWidget);
      final badgeRect =
          tester.getRect(find.byKey(const Key('kapi_home_header_status_badge')));
      expect(badgeRect.right, closeTo(800 - 18, 1.0));

      await tester.tap(find.byKey(const Key('kapi_home_open_apps_btn')));
      expect(openAppsTriggered, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_update_action_btn')));
      expect(updateTriggered, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_update_changelog_btn')));
      expect(changelogTriggered, isTrue);

      await tester.tap(find.byKey(const Key('kapi_home_update_dismiss_btn')));
      expect(updateDismissed, isTrue);

      // Opening the collapsed 1-line permission bar opens the modal with Finder reveal & 3 rows.
      await tester.tap(find.byKey(const Key('kapi_home_open_perms_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_permissions_dialog')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_perms_reveal_app_btn')));
      expect(revealAppTriggered, isTrue);

      await tester.tap(find.byKey(const Key('kapi_perm_action_screen')));
      expect(permTriggered, isTrue);

      await tester.tap(find.byKey(const Key('kapi_perm_action_acc')));
      expect(accTriggered, isTrue);

      await tester.tap(find.byKey(const Key('kapi_perm_action_input')));
      expect(inputTriggered, isTrue);

      await tester.tap(find.byKey(const Key('kapi_perms_close_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_permissions_dialog')), findsNothing);
    });

    testWidgets(
        'handles compact 280px incoming-only (long status text) and outgoing-only layouts without overflow',
        (tester) async {
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);
      var quitTapped = false;

      kapiTranslateOverride = (key) {
        if (key == 'not_ready_status') {
          return 'Not ready. Please check your connection';
        }
        return key;
      };

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: 'secret',
            showOneTimePassword: true,
            passwordVisible: false,
            isIncomingOnly: true,
            isOutgoingOnly: false,
            disableSettings: true,
            serviceStopped: false,
            serviceStatus: SvcStatus.notReady,
            systemError: '',
            systemPermissions: const [],
            idController: idController,
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () {},
            onStartService: () {},
            onQuitIncomingOnly: () => quitTapped = true,
            onConnect: (_, __) {},
          ),
          size: const Size(280, 420),
        ),
      );

      expect(find.byKey(const Key('kapi_home_remote_id_input')), findsNothing);
      expect(find.byKey(const Key('kapi_home_more_btn')), findsNothing);
      await tester.tap(find.byKey(const Key('kapi_home_quit_btn')));
      expect(quitTapped, isTrue);

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '',
            password: '',
            showOneTimePassword: false,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: true,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            systemPermissions: const [],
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

      expect(find.byKey(const Key('kapi_home_server_id')), findsNothing);
      expect(find.byKey(const Key('kapi_home_remote_id_input')), findsOneWidget);
    });

    testWidgets(
        'autocompletes saved peers by name/alias/id and fills selected peer ID',
        (tester) async {
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);
      String? connectedId;

      final savedPeers = [
        Peer(
          id: '1205241953',
          username: 'miyongpeng',
          hostname: 'MacBook-Pro',
          alias: 'Studio Mac',
          platform: 'macOS',
          tags: [],
          hash: '',
          password: '',
          forceAlwaysRelay: false,
          rdpPort: '',
          rdpUsername: '',
          loginName: '',
          device_group_name: '',
          note: '',
        )..online = true,
        Peer(
          id: '987654321',
          username: 'ci',
          hostname: 'Build-Mini',
          alias: '',
          platform: 'macOS',
          tags: [],
          hash: '',
          password: '',
          forceAlwaysRelay: false,
          rdpPort: '',
          rdpUsername: '',
          loginName: '',
          device_group_name: '',
          note: '',
        ),
      ];

      expect(filterKapiAutocompletePeers(savedPeers, 'studio').single.id,
          '1205241953');
      expect(filterKapiAutocompletePeers(savedPeers, '120 524').single.id,
          '1205241953');

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: 'ab12cd',
            showOneTimePassword: true,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            systemPermissions: const [],
            autocompletePeers: savedPeers,
            idController: idController,
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () {},
            onStartService: () {},
            onConnect: (id, _) => connectedId = id,
            initialSection: KapiDesktopNavSection.localHost,
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('kapi_home_remote_id_input')));
      await tester.enterText(
          find.byKey(const Key('kapi_home_remote_id_input')), 'Studio');
      await tester.pumpAndSettle();

      final optionFinder =
          find.byKey(const Key('kapi_home_autocomplete_1205241953'));
      expect(optionFinder, findsOneWidget);
      await tester.tap(optionFinder);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('kapi_home_connect_btn')));
      expect(connectedId, '1205241953');
    });

    testWidgets(
        'refreshes open autocomplete dropdown when new peers arrive asynchronously without re-editing',
        (tester) async {
      final idController = IDTextEditingController();
      final editingController = TextEditingController();
      final focusNode = FocusNode();
      addTearDown(idController.dispose);
      addTearDown(editingController.dispose);
      addTearDown(focusNode.dispose);
      String? connectedId;
      final queriedBatches = <List<String>>[];
      var parentEscCount = 0;

      Peer makePeer(String id, String alias, {bool online = false}) => Peer(
            id: id,
            username: '',
            hostname: '',
            alias: alias,
            platform: 'macOS',
            tags: [],
            hash: '',
            password: '',
            forceAlwaysRelay: false,
            rdpPort: '',
            rdpUsername: '',
            loginName: '',
            device_group_name: '',
            note: '',
          )..online = online;

      final studioPc = makePeer('111222333', 'Studio PC');
      final studioMacOffline = makePeer('1205241953', 'Studio Mac');
      final studioMacOnline =
          makePeer('1205241953', 'Studio Mac', online: true);

      Widget buildWithPeers(List<Peer> peers) => _wrapTheme(
            Focus(
              skipTraversal: true,
              canRequestFocus: false,
              onKeyEvent: (_, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.escape) {
                  parentEscCount++;
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: KapiDesktopHomeContent(
                serverId: '360 934 354',
                password: 'ab12cd',
                showOneTimePassword: true,
                passwordVisible: false,
                isIncomingOnly: false,
                isOutgoingOnly: false,
                disableSettings: false,
                serviceStopped: false,
                serviceStatus: SvcStatus.ready,
                systemError: '',
                systemPermissions: const [],
                autocompletePeers: peers,
                onAutocompleteMatches: (matches) =>
                    queriedBatches.add(matches.map((p) => p.id).toList()),
                idController: idController,
                idEditingController: editingController,
                idFocusNode: focusNode,
                onCopyId: () {},
                onCopyPassword: () {},
                onTogglePasswordVisible: () {},
                onRefreshPassword: () {},
                onOpenSettings: () {},
                onOpenSafetySettings: () {},
                onStartService: () {},
                onConnect: (id, _) => connectedId = id,
                initialSection: KapiDesktopNavSection.localHost,
              ),
            ),
          );

      // Initially only Recent's Studio PC is loaded.
      await tester.pumpWidget(buildWithPeers([studioPc]));
      await tester.tap(find.byKey(const Key('kapi_home_remote_id_input')));
      await tester.enterText(
          find.byKey(const Key('kapi_home_remote_id_input')), 'Studio');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_home_autocomplete_111222333')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_home_autocomplete_1205241953')),
          findsNothing);
      expect(queriedBatches, [
        ['111222333'],
      ]);

      // Address-book sync delivers Studio Mac while 'Studio' is still open ->
      // dropdown refreshes AND triggers online query for the updated match set.
      await tester.pumpWidget(buildWithPeers([studioPc, studioMacOffline]));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_home_autocomplete_111222333')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_home_autocomplete_1205241953')),
          findsOneWidget);
      expect(queriedBatches, [
        ['111222333'],
        ['111222333', '1205241953'],
      ]);

      // Online status flip alone does NOT re-trigger duplicate online query.
      await tester.pumpWidget(buildWithPeers([studioPc, studioMacOnline]));
      await tester.pumpAndSettle();
      expect(queriedBatches.length, 2);

      // Pressing Escape dismisses suggestions (consumed) while keeping query & focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_home_autocomplete_1205241953')),
          findsNothing);
      expect(editingController.text, 'Studio');
      expect(focusNode.hasFocus, isTrue);
      expect(parentEscCount, 0);

      // Pressing Escape again while suggestions are hidden propagates to parent.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(parentEscCount, 1);

      // A later user edit matching the same IDs still reaches onAutocompleteMatches
      // (so AllPeersLoader.queryOnlines's 5s throttle can refresh online state).
      await tester.enterText(
          find.byKey(const Key('kapi_home_remote_id_input')), 'Studio ');
      await tester.pumpAndSettle();
      expect(queriedBatches.length, 3);
      expect(queriedBatches.last, ['111222333', '1205241953']);
      await tester
          .tap(find.byKey(const Key('kapi_home_autocomplete_1205241953')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kapi_home_connect_btn')));
      expect(connectedId, '1205241953');
    });
  });

  group('KapiConnectionCardContent & collapse eligibility', () {
    List<KapiCmPermissionItem> samplePermissions() => const [
          KapiCmPermissionItem(
            name: 'keyboard',
            label: 'Keyboard',
            tooltip: 'Enable keyboard/mouse',
            icon: Icons.keyboard_outlined,
            enabled: true,
          ),
          KapiCmPermissionItem(
            name: 'clipboard',
            label: 'Clipboard',
            tooltip: 'Enable clipboard',
            icon: Icons.content_paste_outlined,
            enabled: true,
          ),
          KapiCmPermissionItem(
            name: 'restart',
            label: 'Restart',
            tooltip: 'Enable remote restart',
            icon: Icons.restart_alt_rounded,
            enabled: false,
          ),
        ];

    test('canCollapseKapiCmCard rejects stale/chat/multi-client/disposed states',
        () {
      expect(
        canCollapseKapiCmCard(
          mounted: true,
          sameClient: true,
          authorized: true,
          disconnected: false,
          isShowCMSidePage: false,
          inVoiceCall: false,
          incomingVoiceCall: false,
          clientCount: 1,
        ),
        isTrue,
      );
      // Chat opened during 120ms checkClickTime delay -> refuse collapse.
      expect(
        canCollapseKapiCmCard(
          mounted: true,
          sameClient: true,
          authorized: true,
          disconnected: false,
          isShowCMSidePage: true,
          inVoiceCall: false,
          incomingVoiceCall: false,
          clientCount: 1,
        ),
        isFalse,
      );
      // Disposed, swapped client, multi-client, or voice call -> refuse collapse.
      expect(
        canCollapseKapiCmCard(
          mounted: false,
          sameClient: true,
          authorized: true,
          disconnected: false,
          isShowCMSidePage: false,
          inVoiceCall: false,
          incomingVoiceCall: false,
          clientCount: 1,
        ),
        isFalse,
      );
      expect(
        canCollapseKapiCmCard(
          mounted: true,
          sameClient: false,
          authorized: true,
          disconnected: false,
          isShowCMSidePage: false,
          inVoiceCall: false,
          incomingVoiceCall: false,
          clientCount: 1,
        ),
        isFalse,
      );
      expect(
        canCollapseKapiCmCard(
          mounted: true,
          sameClient: true,
          authorized: true,
          disconnected: false,
          isShowCMSidePage: false,
          inVoiceCall: false,
          incomingVoiceCall: false,
          clientCount: 2,
        ),
        isFalse,
      );
    });

    test(
        'KapiCmWindowSizeController reconciles back to 700x490 when chat opens mid-collapse resize',
        () async {
      final appliedSizes = <Size>[];
      final firstResizeGate = Completer<void>();
      var chatOpen = false;
      var callIndex = 0;

      final controller = KapiCmWindowSizeController(
        resize: (size) async {
          appliedSizes.add(size);
          if (callIndex++ == 0) {
            await firstResizeGate.future;
          }
        },
      );

      final capsuleWindowSize = resolveKapiCmCapsuleWindowSize();

      // Start collapsing to platform-aware capsule outer window while chat is not yet marked open.
      final collapseFuture = controller.setCollapsed(
        true,
        canCollapseNow: () => !chatOpen,
        isChatOpenNow: () => chatOpen,
      );
      await Future<void>.delayed(Duration.zero);
      expect(appliedSizes, [capsuleWindowSize]);

      // While capsule collapse resize is in flight, incoming message finishes opening chat.
      chatOpen = true;
      firstResizeGate.complete();
      await collapseFuture;

      // Post-await reconciliation immediately restores 700x490 open-chat size.
      expect(
        appliedSizes,
        [capsuleWindowSize, kConnectionManagerWindowSizeOpenChat],
      );
      expect(controller.collapsed, isFalse);
      expect(controller.windowNeedsRestore, isFalse);
    });

    test(
        'KapiCmWindowSizeController serializes reconcileWhenNotCollapsible strictly after in-flight collapse',
        () async {
      final appliedSizes = <Size>[];
      final firstResizeGate = Completer<void>();
      var chatOpen = false;
      var callIndex = 0;

      final controller = KapiCmWindowSizeController(
        resize: (size) async {
          appliedSizes.add(size);
          if (callIndex++ == 0) {
            await firstResizeGate.future;
          }
        },
      );

      final capsuleWindowSize = resolveKapiCmCapsuleWindowSize();

      final collapseFuture = controller.setCollapsed(
        true,
        canCollapseNow: () => !chatOpen,
        isChatOpenNow: () => chatOpen,
      );
      await Future<void>.delayed(Duration.zero);

      // Chat opens and build triggers reconcileWhenNotCollapsible while capsule collapse resize is still running.
      chatOpen = true;
      final reconcileFuture = controller.reconcileWhenNotCollapsible(
        isChatOpenNow: () => chatOpen,
      );
      await Future<void>.delayed(Duration.zero);

      // Before first resize finishes, only the initial capsule collapse resize has started.
      expect(appliedSizes, [capsuleWindowSize]);

      firstResizeGate.complete();
      await Future.wait([collapseFuture, reconcileFuture]);

      // Reconciled 700x490 strictly lands LAST after capsule collapse resize finishes.
      expect(
        appliedSizes,
        [capsuleWindowSize, kConnectionManagerWindowSizeOpenChat],
      );
      expect(controller.collapsed, isFalse);
      expect(controller.windowNeedsRestore, isFalse);
    });

    test(
        'KapiCmWindowSizeController repairs window to 700x490 when local Chat click overlaps in-flight collapse',
        () async {
      final appliedSizes = <Size>[];
      final collapseResizeGate = Completer<void>();
      var chatOpen = false;
      var callIndex = 0;

      final controller = KapiCmWindowSizeController(
        resize: (size) async {
          appliedSizes.add(size);
          if (callIndex++ == 0) {
            await collapseResizeGate.future;
          }
        },
      );

      final capsuleWindowSize = resolveKapiCmCapsuleWindowSize();

      // 1. User clicks Collapse -> platform-aware capsule resize starts and is in flight.
      final collapseFuture = controller.setCollapsed(
        true,
        canCollapseNow: () => !chatOpen,
        isChatOpenNow: () => chatOpen,
      );
      await Future<void>.delayed(Duration.zero);
      expect(appliedSizes, [capsuleWindowSize]);

      // 2. User clicks Chat locally while incoming message is opening chat.
      controller.markChatOpening();
      expect(controller.collapsed, isFalse);
      expect(controller.windowNeedsRestore, isTrue);

      // 3. Incoming chat resize finishes and marks chat open BEFORE capsule resize finishes.
      chatOpen = true;
      collapseResizeGate.complete();
      await collapseFuture;

      // 4. Post-await reconciliation was NOT skipped and restores 700x490 last.
      expect(
        appliedSizes,
        [capsuleWindowSize, kConnectionManagerWindowSizeOpenChat],
      );
      expect(controller.collapsed, isFalse);
      expect(controller.windowNeedsRestore, isFalse);
    });

    testWidgets(
        'renders authorized card, toggles permission, handles unread badge, collapse & disconnect',
        (tester) async {
      String? toggledPerm;
      bool? toggledValue;
      var collapseToggled = false;
      var chatOpened = false;
      var disconnected = false;

      await tester.pumpWidget(
        _wrapTheme(
          KapiConnectionCardContent(
            peerName: 'Miyongpeng',
            peerId: '1205241953',
            authorized: true,
            disconnected: false,
            collapsed: false,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:00:05',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            unreadChatCount: 2,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: samplePermissions(),
            showAccept: false,
            showElevation: false,
            onToggleCollapsed: () => collapseToggled = true,
            onOpenChat: () => chatOpened = true,
            onTogglePermission: (name, enabled) {
              toggledPerm = name;
              toggledValue = enabled;
            },
            onDisconnect: () => disconnected = true,
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: const Size(300, 462),
        ),
      );

      expect(find.text('Miyongpeng'), findsOneWidget);
      // Ultra-minimal UU card omits redundant Peer ID when peerName is present.
      expect(find.text('1205241953'), findsNothing);
      expect(find.text('2 / 3'), findsOneWidget);
      expect(find.byKey(const Key('kapi_cm_chat_unread_dot')), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_cm_perm_restart')));
      expect(toggledPerm, 'restart');
      expect(toggledValue, isTrue);

      await tester.tap(find.byKey(const Key('kapi_cm_chat_btn')));
      expect(chatOpened, isTrue);

      await tester.tap(find.byKey(const Key('kapi_cm_collapse_btn')));
      expect(collapseToggled, isTrue);

      await tester.tap(find.byKey(const Key('kapi_cm_disconnect_btn')));
      expect(disconnected, isTrue);
    });

    testWidgets('renders collapsed mini-pill without overflow and expands/disconnects',
        (tester) async {
      var expanded = false;
      var disconnected = false;

      await tester.pumpWidget(
        _wrapTheme(
          KapiConnectionCardContent(
            peerName: 'Miyongpeng',
            peerId: '1205241953',
            authorized: true,
            disconnected: false,
            collapsed: true,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:12:34',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: samplePermissions(),
            showAccept: false,
            showElevation: false,
            onToggleCollapsed: () => expanded = true,
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () => disconnected = true,
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          brightness: Brightness.dark,
          size: const Size(300, 68),
        ),
      );

      expect(find.byKey(const Key('kapi_cm_collapsed_pill')), findsOneWidget);
      expect(find.text('00:12:34'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_cm_expand_btn')));
      expect(expanded, isTrue);

      await tester.tap(find.byKey(const Key('kapi_cm_mini_disconnect_btn')));
      expect(disconnected, isTrue);
    });

    testWidgets(
        'respects read-only permissions, unauth accept/cancel, voice call, and disconnected close',
        (tester) async {
      var permTapped = false;
      var accepted = false;
      var acceptedElevate = false;
      var closed = false;
      var voiceAccepted = false;
      var voiceStopped = false;

      await tester.pumpWidget(
        _wrapTheme(
          KapiConnectionCardContent(
            peerName: 'Guest',
            peerId: '998877665',
            authorized: false,
            disconnected: false,
            collapsed: false,
            canCollapse: false,
            sessionTypeTag: null,
            durationText: '00:00:00',
            avatarWidget: null,
            showChatButton: false,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: false,
            permissions: samplePermissions(),
            showAccept: true,
            showElevation: true,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) => permTapped = true,
            onDisconnect: () {},
            onAccept: () => accepted = true,
            onAcceptAndElevate: () => acceptedElevate = true,
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: const Size(300, 462),
        ),
      );

      await tester.tap(find.byKey(const Key('kapi_cm_perm_keyboard')));
      expect(permTapped, isFalse);

      await tester.tap(find.byKey(const Key('kapi_cm_accept_btn')));
      expect(accepted, isTrue);

      await tester.tap(find.byKey(const Key('kapi_cm_accept_elevate_btn')));
      expect(acceptedElevate, isTrue);

      await tester.pumpWidget(
        _wrapTheme(
          KapiConnectionCardContent(
            peerName: 'Caller',
            peerId: '998877665',
            authorized: true,
            disconnected: false,
            collapsed: false,
            canCollapse: false,
            sessionTypeTag: null,
            durationText: '00:01:02',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: samplePermissions(),
            showAccept: false,
            showElevation: false,
            incomingVoiceCall: true,
            inVoiceCall: true,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () {},
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
            onAcceptVoiceCall: () => voiceAccepted = true,
            onCloseVoiceCall: () => voiceStopped = true,
          ),
          size: const Size(300, 462),
        ),
      );

      await tester.tap(find.byKey(const Key('kapi_cm_voice_accept_btn')));
      expect(voiceAccepted, isTrue);
      await tester.tap(find.byKey(const Key('kapi_cm_voice_stop_btn')));
      expect(voiceStopped, isTrue);

      await tester.pumpWidget(
        _wrapTheme(
          KapiConnectionCardContent(
            peerName: 'Guest',
            peerId: '998877665',
            authorized: true,
            disconnected: true,
            collapsed: false,
            canCollapse: false,
            sessionTypeTag: null,
            durationText: '00:01:02',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: false,
            canModifyPermissions: true,
            permissions: const [],
            showAccept: false,
            showElevation: false,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () {},
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () => closed = true,
          ),
          size: const Size(300, 462),
        ),
      );

      await tester.tap(find.byKey(const Key('kapi_cm_close_btn')));
      expect(closed, isTrue);
    });
  });

  group('KapiSsoLogin', () {
    test('computes macOS api-server bootstrap safely without hijacking custom servers',
        () {
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'uu.kapi.work',
          currentApiServer: '',
          initFlag: '',
        ),
        kKapiMacDefaultApiServer,
      );
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'https://UU.KAPI.WORK:21116/',
          currentApiServer: '',
          initFlag: '',
        ),
        kKapiMacDefaultApiServer,
      );
      // Respects existing API server.
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'uu.kapi.work',
          currentApiServer: 'https://custom-api.example.com',
          initFlag: '',
        ),
        isNull,
      );
      // Never hijacks third-party or public ID server.
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'rs.other-company.com',
          currentApiServer: '',
          initFlag: '',
        ),
        isNull,
      );
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: '',
          currentApiServer: '',
          initFlag: '',
        ),
        isNull,
      );
      // Respects one-time init flag on passive startup, but restores on explicit login.
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'uu.kapi.work',
          currentApiServer: '',
          initFlag: 'Y',
          forceForExplicitLogin: false,
        ),
        isNull,
      );
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'uu.kapi.work',
          currentApiServer: '',
          initFlag: 'Y',
          forceForExplicitLogin: true,
        ),
        kKapiMacDefaultApiServer,
      );
    });

    test('parses OIDC providers and formats ZH/EN button labels', () {
      final providers = parseKapiOidcProviders([
        {'name': 'kapi-sso', 'display_name': '公司 SSO'},
        {'name': 'kapi-sso', 'display_name': 'duplicate'},
        'github',
      ]);
      expect(providers.length, 2);
      expect(providers[0].op, 'kapi-sso');
      expect(providers[0].displayName, '公司 SSO');
      expect(formatKapiSsoButtonLabel(providers[0], isZh: true), '使用公司 SSO 登录');
      expect(formatKapiSsoButtonLabel(providers[0], isZh: false),
          'Continue with 公司 SSO');
      expect(providers[1].op, 'github');
      expect(providers[1].displayName, 'GitHub');
    });

    test('re-login unconditionally overwrites stale local access_token',
        () async {
      final localOptions = <String, String>{
        'access_token': 'stale-expired-token',
      };
      final persisted = <String>[];

      final ok = await completeKapiDesktopSsoAuthBody(
        {
          'type': HttpType.kAuthResTypeToken,
          'access_token': 'fresh-sso-token-2026',
        },
        parseAuthBody: LoginResponse.fromJson,
        persistAccessToken: (token) async {
          persisted.add(token);
          localOptions['access_token'] = token;
        },
      );

      expect(ok, isTrue);
      expect(persisted, const ['fresh-sso-token-2026']);
      expect(localOptions['access_token'], 'fresh-sso-token-2026');

      // Empty token or non-token response does not overwrite the stored token.
      final rejectedEmpty = await completeKapiDesktopSsoAuthBody(
        {
          'type': HttpType.kAuthResTypeToken,
          'access_token': '',
        },
        parseAuthBody: LoginResponse.fromJson,
        persistAccessToken: (token) async {
          persisted.add(token);
          localOptions['access_token'] = token;
        },
      );
      expect(rejectedEmpty, isFalse);
      expect(localOptions['access_token'], 'fresh-sso-token-2026');
      expect(persisted, const ['fresh-sso-token-2026']);
    });

    testWidgets(
        'renders pure Company SSO modal with zero username/password inputs and supports waiting/cancel/error states',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      KapiOidcProvider? selected;
      var canceled = false;
      var retried = false;
      var openedBrowserUrl = '';
      var copiedUrl = '';
      var closed = false;

      const kapiProvider = KapiOidcProvider(
        op: 'kapi-sso',
        displayName: '公司 SSO',
      );

      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiSsoLoginDialogContent(
              isLoadingOptions: false,
              providers: const [kapiProvider],
              onSelectProvider: (p) => selected = p,
              onCancelAuth: () => canceled = true,
              onRetryLoad: () => retried = true,
              onOpenAuthUrl: (u) => openedBrowserUrl = u,
              onCopyAuthUrl: (u) => copiedUrl = u,
              onClose: () => closed = true,
            ),
          ),
        ),
      );

      expect(find.byType(TextField), findsNothing);
      expect(find.text('使用公司 SSO 登录'), findsOneWidget);
      expect(find.text('暂不登录'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_sso_primary_btn')));
      expect(selected?.op, 'kapi-sso');

      await tester.tap(find.byKey(const Key('kapi_sso_skip_btn')));
      expect(closed, isTrue);

      // Waiting state displays browser link actions and cancel button.
      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiSsoLoginDialogContent(
              isLoadingOptions: false,
              providers: const [kapiProvider],
              activeOp: 'kapi-sso',
              authUrl: 'https://sso.example.com/auth?code=1',
              onSelectProvider: (_) {},
              onCancelAuth: () => canceled = true,
              onRetryLoad: () {},
              onOpenAuthUrl: (u) => openedBrowserUrl = u,
              onCopyAuthUrl: (u) => copiedUrl = u,
              onClose: () {},
            ),
          ),
        ),
      );

      expect(find.text('正在等待浏览器 SSO 授权…'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_sso_open_browser_btn')));
      expect(openedBrowserUrl, 'https://sso.example.com/auth?code=1');
      await tester.tap(find.byKey(const Key('kapi_sso_copy_url_btn')));
      expect(copiedUrl, 'https://sso.example.com/auth?code=1');
      await tester.tap(find.byKey(const Key('kapi_sso_cancel_auth_btn')));
      expect(canceled, isTrue);

      // Error state without providers shows retry button and zero password fields.
      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiSsoLoginDialogContent(
              isLoadingOptions: false,
              providers: const [],
              errorMessage: 'Network error',
              onSelectProvider: (_) {},
              onCancelAuth: () {},
              onRetryLoad: () => retried = true,
              onClose: () {},
            ),
          ),
        ),
      );
      expect(find.byType(TextField), findsNothing);
      expect(find.byKey(const Key('kapi_sso_error_box')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_sso_retry_btn')));
      expect(retried, isTrue);
    });

    testWidgets(
        'home sidebar and header toggle prominently between logged-out SSO buttons and logged-in user card',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);

      var ssoClickCount = 0;
      var loggedOut = false;

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: 'secret',
            showOneTimePassword: true,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            isLoggedIn: false,
            onOpenSsoLogin: () => ssoClickCount++,
            onLogout: () => loggedOut = true,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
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

      expect(find.byKey(const Key('kapi_home_sidebar_sso_btn')), findsOneWidget);
      expect(find.byKey(const Key('kapi_home_header_sso_btn')), findsOneWidget);
      expect(find.byKey(const Key('kapi_home_sidebar_user_card')), findsNothing);

      await tester.tap(find.byKey(const Key('kapi_home_sidebar_sso_btn')));
      await tester.tap(find.byKey(const Key('kapi_home_header_sso_btn')));
      expect(ssoClickCount, 2);

      // Logged-in state shows user card + logout and hides header SSO button.
      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: 'secret',
            showOneTimePassword: true,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            isLoggedIn: true,
            accountDisplayName: 'miyongpeng',
            onOpenSsoLogin: () {},
            onLogout: () => loggedOut = true,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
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

      expect(find.byKey(const Key('kapi_home_sidebar_sso_btn')), findsNothing);
      expect(find.byKey(const Key('kapi_home_header_sso_btn')), findsNothing);
      expect(
          find.byKey(const Key('kapi_home_sidebar_user_card')), findsOneWidget);
      expect(find.text('miyongpeng'), findsOneWidget);
      expect(find.text('公司 SSO'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_home_sidebar_logout_btn')));
      expect(loggedOut, isTrue);
    });
  });

  group('KapiDesktopPeersPanel', () {
    test('computes converged segmented tabs for unlogged vs logged-in states',
        () {
      expect(
        computeKapiPeerTabs(
          isLoggedIn: false,
          discoveryEnabled: true,
          abEnabled: true,
          groupEnabled: true,
        ),
        const [
          KapiPeerTabKind.recent,
          KapiPeerTabKind.lan,
        ],
      );
      expect(
        computeKapiPeerTabs(
          isLoggedIn: true,
          discoveryEnabled: true,
          abEnabled: true,
          groupEnabled: true,
        ),
        const [
          KapiPeerTabKind.myDevices,
          KapiPeerTabKind.shared,
        ],
      );
      expect(
        computeKapiPeerTabs(
          isLoggedIn: false,
          discoveryEnabled: false,
          abEnabled: true,
          groupEnabled: true,
        ),
        const [KapiPeerTabKind.recent],
      );
      expect(
        computeKapiPeerTabs(
          isLoggedIn: true,
          discoveryEnabled: true,
          abEnabled: false,
          groupEnabled: false,
        ),
        const [KapiPeerTabKind.recent, KapiPeerTabKind.lan],
      );
    });

    testWidgets(
        'renders segmented pills, clean empty state without sad face, device cards, search, and view toggle',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Configure' ? '配置' : key;
      KapiPeerTabKind selectedTab = KapiPeerTabKind.recent;
      KapiPeerEntry? connectedEntry;
      KapiPeerCardAction? triggeredAction;
      var toggledView = false;

      // 1. Clean empty state (no sad face icon).
      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [
              KapiPeerTabKind.recent,
              KapiPeerTabKind.lan,
            ],
            activeTab: KapiPeerTabKind.recent,
            entries: const [],
            onSelectTab: (t) => selectedTab = t,
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () => toggledView = true,
            onConnect: (e) => connectedEntry = e,
            onAction: (_, a) => triggeredAction = a,
          ),
          size: const Size(580, 260),
        ),
      );

      expect(find.byKey(const Key('kapi_peers_empty_state')), findsOneWidget);
      expect(find.text('暂无会话'), findsOneWidget);
      expect(find.byIcon(Icons.sentiment_very_dissatisfied_rounded),
          findsNothing);

      await tester.tap(find.byKey(const Key('kapi_peers_tab_lan')));
      expect(selectedTab, KapiPeerTabKind.lan);

      // 2. Populated logged-in cloud devices with search and menu actions.
      final entries = [
        KapiPeerEntry(
          peer: Peer(
            id: '529104882',
            username: 'yomi',
            hostname: 'Mac-Studio',
            alias: '办公室 Mac Studio',
            platform: 'macOS',
            tags: [],
            hash: '',
            password: '',
            forceAlwaysRelay: false,
            rdpPort: '',
            rdpUsername: '',
            loginName: '',
            device_group_name: '',
            note: '',
          )..online = true,
          sourceTab: PeerTabIndex.ab,
          tag: '云端同步',
          canRename: true,
          canRemove: true,
        ),
        KapiPeerEntry(
          peer: Peer(
            id: '309776521',
            username: 'dev',
            hostname: 'Ubuntu-Test',
            alias: '研发测试机 Ubuntu',
            platform: 'Linux',
            tags: [],
            hash: '',
            password: '',
            forceAlwaysRelay: false,
            rdpPort: '',
            rdpUsername: '',
            loginName: '',
            device_group_name: '',
            note: '',
          )..online = false,
          sourceTab: PeerTabIndex.ab,
          tag: '云端同步',
        ),
      ];

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [
              KapiPeerTabKind.myDevices,
              KapiPeerTabKind.shared,
              KapiPeerTabKind.recent,
            ],
            activeTab: KapiPeerTabKind.myDevices,
            entries: entries,
            isGridView: true,
            searchExpanded: true,
            searchQuery: 'Studio',
            onSelectTab: (_) {},
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () => toggledView = true,
            onConnect: (e) => connectedEntry = e,
            onAction: (_, a) => triggeredAction = a,
          ),
          size: const Size(580, 260),
        ),
      );

      expect(find.byKey(const Key('kapi_peer_card_529104882')), findsOneWidget);
      expect(find.byKey(const Key('kapi_peer_card_309776521')), findsNothing);
      expect(find.text('办公室 Mac Studio'), findsOneWidget);
      expect(find.text('云端同步'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_peer_connect_529104882')));
      expect(connectedEntry?.peer.id, '529104882');

      await tester.tap(find.byKey(const Key('kapi_peers_view_toggle_btn')));
      expect(toggledView, isTrue);

      await tester.tap(find.byKey(const Key('kapi_peer_menu_529104882')));
      await tester.pumpAndSettle();
      // Simplified menu removes camera, terminal, TCP tunneling, and request approval.
      expect(find.text('查看摄像头'), findsNothing);
      expect(find.text('终端 (beta)'), findsNothing);
      expect(find.text('TCP 隧道'), findsNothing);
      expect(find.text('请求批准 · 连接'), findsNothing);
      expect(find.text('复制设备码'), findsNothing);
      await tester.tap(find.text('传输文件'));
      await tester.pumpAndSettle();
      expect(triggeredAction, KapiPeerCardAction.fileTransfer);
    });

    test(
        'resolves online status from callback_query_onlines, shared AB overrides, and self ready state',
        () {
      final overrides = <String, bool>{};

      // Shared address book peer starts with peer.online == false on its Peer instance.
      final sharedPeer = Peer(
        id: '884210931',
        username: 'alice',
        hostname: 'Alice-RustDesk',
        alias: 'Alice PC',
        platform: 'Windows',
        tags: [],
        hash: '',
        password: '',
        forceAlwaysRelay: false,
        rdpPort: '',
        rdpUsername: '',
        loginName: '',
        device_group_name: '',
        note: '',
      )..online = false;

      final selfPeer = Peer(
        id: '360934354',
        username: 'me',
        hostname: 'My-Mac',
        alias: '本机 Mac',
        platform: 'macOS',
        tags: [],
        hash: '',
        password: '',
        forceAlwaysRelay: false,
        rdpPort: '',
        rdpUsername: '',
        loginName: '',
        device_group_name: '',
        note: '',
      )..online = false;

      // Before any callback: remote peer is offline; self peer is immediately online when svcStatus == ready.
      expect(
        resolveKapiPeerOnline(
          peer: sharedPeer,
          isSelf: false,
          serviceStatus: SvcStatus.ready,
          onlineOverrides: overrides,
        ),
        isFalse,
      );
      expect(
        resolveKapiPeerOnline(
          peer: selfPeer,
          isSelf: true,
          serviceStatus: SvcStatus.ready,
          onlineOverrides: overrides,
        ),
        isTrue,
      );
      expect(
        resolveKapiPeerOnline(
          peer: selfPeer,
          isSelf: true,
          serviceStatus: SvcStatus.connecting,
          onlineOverrides: overrides,
        ),
        isFalse,
      );

      // callback_query_onlines marks remote RustDesk/KapiDesk peer online (handles spaced IDs too).
      final changed1 = applyKapiOnlineEvent(
        {'onlines': '884 210 931,529104882', 'offlines': ''},
        overrides,
      );
      expect(changed1, isTrue);
      expect(
        resolveKapiPeerOnline(
          peer: sharedPeer,
          isSelf: false,
          serviceStatus: SvcStatus.ready,
          onlineOverrides: overrides,
        ),
        isTrue,
      );

      // Idempotent repeat callback reports no change.
      expect(
        applyKapiOnlineEvent(
          {'onlines': '884210931', 'offlines': ''},
          overrides,
        ),
        isFalse,
      );

      // Going offline overrides even a stale peer.online == true.
      sharedPeer.online = true;
      final changed2 = applyKapiOnlineEvent(
        {'onlines': '', 'offlines': '884210931'},
        overrides,
      );
      expect(changed2, isTrue);
      expect(
        resolveKapiPeerOnline(
          peer: sharedPeer,
          isSelf: false,
          serviceStatus: SvcStatus.ready,
          onlineOverrides: overrides,
        ),
        isFalse,
      );
    });

    testWidgets(
        'renders clear green online dot + 在线 vs gray dot + 离线 for resolved peer statuses',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Configure' ? '配置' : key;

      final onlineSharedPeer = Peer(
        id: '884210931',
        username: 'alice',
        hostname: 'Alice-PC',
        alias: '共享设备在线',
        platform: 'Windows',
        tags: [],
        hash: '',
        password: '',
        forceAlwaysRelay: false,
        rdpPort: '',
        rdpUsername: '',
        loginName: '',
        device_group_name: '',
        note: '',
      )..online = false; // Raw peer.online stale false; entry override is true.

      final offlinePeer = Peer(
        id: '309776521',
        username: 'bob',
        hostname: 'Bob-Linux',
        alias: '测试机离线',
        platform: 'Linux',
        tags: [],
        hash: '',
        password: '',
        forceAlwaysRelay: false,
        rdpPort: '',
        rdpUsername: '',
        loginName: '',
        device_group_name: '',
        note: '',
      )..online = false;

      final entries = [
        KapiPeerEntry(
          peer: onlineSharedPeer,
          sourceTab: PeerTabIndex.ab,
          tag: '来自 Alice',
          online: true,
        ),
        KapiPeerEntry(
          peer: offlinePeer,
          sourceTab: PeerTabIndex.ab,
          tag: '来自 Bob',
          online: false,
        ),
      ];

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [KapiPeerTabKind.shared],
            activeTab: KapiPeerTabKind.shared,
            entries: entries,
            isGridView: true,
            onSelectTab: (_) {},
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () {},
            onConnect: (_) {},
            onAction: (_, __) {},
          ),
          brightness: Brightness.light,
          size: const Size(620, 220),
        ),
      );

      expect(find.byKey(const Key('kapi_peer_status_label_884210931')),
          findsOneWidget);
      expect(find.text('在线'), findsOneWidget);
      expect(find.text('离线'), findsOneWidget);

      final onlineDot = tester.widget<Container>(
        find.byKey(const Key('kapi_peer_status_dot_884210931')),
      );
      final onlineDeco = onlineDot.decoration as BoxDecoration;
      expect(onlineDeco.color, const Color(0xFF16A34A));

      final offlineDot = tester.widget<Container>(
        find.byKey(const Key('kapi_peer_status_dot_309776521')),
      );
      final offlineDeco = offlineDot.decoration as BoxDecoration;
      expect(offlineDeco.color, isNot(const Color(0xFF16A34A)));
      expect(offlineDeco.color, isNot(const Color(0xFF22C55E)));
      expect(tester.takeException(), isNull);

      // Dark mode uses crisp #22C55E green dot.
      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [KapiPeerTabKind.shared],
            activeTab: KapiPeerTabKind.shared,
            entries: entries,
            isGridView: true,
            onSelectTab: (_) {},
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () {},
            onConnect: (_) {},
            onAction: (_, __) {},
          ),
          brightness: Brightness.dark,
          size: const Size(620, 220),
        ),
      );

      final darkOnlineDot = tester.widget<Container>(
        find.byKey(const Key('kapi_peer_status_dot_884210931')),
      );
      final darkOnlineDeco = darkOnlineDot.decoration as BoxDecoration;
      expect(darkOnlineDeco.color, const Color(0xFF22C55E));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'KapiSafetyLayout keeps advanced security toggle interactive while locked and builds children lazily',
        (tester) async {
      var expanded = false;
      var innerTapped = 0;
      var builderCalls = 0;
      await tester.pumpWidget(
        _wrapTheme(
          StatefulBuilder(
            builder: (context, setState) => KapiSafetyLayout(
              locked: true,
              lockBanner: const Text('Unlock Security Settings'),
              primaryChildren: const [Text('Passwordless'), Text('Password')],
              advancedTitle: '高级安全设置',
              advancedExpanded: expanded,
              onToggleAdvanced: () => setState(() => expanded = !expanded),
              advancedChildrenBuilder: () {
                builderCalls++;
                return [
                  TextButton(
                    key: const Key('locked_inner_btn'),
                    onPressed: () => innerTapped++,
                    child: const Text('2FA'),
                  ),
                ];
              },
            ),
          ),
        ),
      );

      expect(find.text('高级安全设置'), findsOneWidget);
      expect(find.byKey(const Key('desktop_safety_advanced_content')),
          findsNothing);
      expect(builderCalls, 0);

      // Even when locked == true, toggling Advanced Security must open read-only view.
      await tester.tap(find.byKey(const Key('desktop_safety_advanced_toggle')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('desktop_safety_advanced_content')),
          findsOneWidget);
      expect(find.text('2FA'), findsOneWidget);
      expect(builderCalls, 1);

      // Inner advanced controls remain blocked by preventMouseKeyBuilder while locked.
      await tester.tap(find.byKey(const Key('locked_inner_btn')),
          warnIfMissed: false);
      await tester.pump();
      expect(innerTapped, 0);
    });

    testWidgets(
        'logged-in shared peer menu keeps Add to My Devices and omits removed Favorite toggle',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      addTearDown(() => kapiTranslateOverride = null);
      final actions = <KapiPeerCardAction>[];
      final entry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '777111222',
          'hostname': 'Colleague-Mac',
        }),
        sourceTab: PeerTabIndex.ab,
        tag: '来自 bob',
        online: true,
        canAddToMyDevices: true,
      );
      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [
              KapiPeerTabKind.myDevices,
              KapiPeerTabKind.shared,
              KapiPeerTabKind.recent,
            ],
            activeTab: KapiPeerTabKind.shared,
            entries: [entry],
            onSelectTab: (_) {},
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () {},
            onConnect: (_) {},
            onAction: (_, action) => actions.add(action),
          ),
          size: const Size(640, 320),
        ),
      );

      await tester.tap(find.byKey(const Key('kapi_peer_menu_777111222')));
      await tester.pumpAndSettle();
      expect(find.text('保存到我的设备'), findsOneWidget);
      expect(find.text('收藏'), findsNothing);
      expect(find.text('取消收藏'), findsNothing);

      await tester.tap(find.text('保存到我的设备'));
      await tester.pumpAndSettle();
      expect(actions, [KapiPeerCardAction.addToMyDevices]);
    });

    test(
        'LAN merge, refresh visibility, and stable >32 favorite pinning behave consistently',
        () {
      final standardLoggedIn = computeKapiPeerTabs(
        isLoggedIn: true,
        discoveryEnabled: true,
        abEnabled: true,
        groupEnabled: true,
      );
      expect(
        shouldMergeLanIntoRecent(
          isLoggedIn: true,
          discoveryEnabled: true,
          visibleTabs: standardLoggedIn,
        ),
        isTrue,
      );
      expect(
        shouldShowKapiPeersRefresh(
          activeTab: KapiPeerTabKind.recent,
          isLoggedIn: true,
          discoveryEnabled: true,
          visibleTabs: standardLoggedIn,
        ),
        isTrue,
      );

      // When AB & group are disabled, a dedicated LAN tab exists -> do NOT duplicate LAN in Recent.
      final fallbackLoggedIn = computeKapiPeerTabs(
        isLoggedIn: true,
        discoveryEnabled: true,
        abEnabled: false,
        groupEnabled: false,
      );
      expect(
        shouldMergeLanIntoRecent(
          isLoggedIn: true,
          discoveryEnabled: true,
          visibleTabs: fallbackLoggedIn,
        ),
        isFalse,
      );
      expect(
        shouldShowKapiPeersRefresh(
          activeTab: KapiPeerTabKind.recent,
          isLoggedIn: true,
          discoveryEnabled: true,
          visibleTabs: fallbackLoggedIn,
        ),
        isFalse,
      );

      // Stable partitioning over 50 items preserves exact relative order (>32 Quicksort threshold).
      final items = List<int>.generate(50, (i) => i);
      final pinned = stablePinKapiPeers<int>(
        items,
        (v) => (v == 45 || v == 3 || v == 38) ? 0 : 1,
      );
      expect(pinned.sublist(0, 3), [3, 38, 45]);
      final rest = pinned.sublist(3);
      for (var i = 1; i < rest.length; i++) {
        expect(rest[i], greaterThan(rest[i - 1]));
      }
    });

    testWidgets(
        'Home hides passwordless banner and sidebar amber dot once same-account passwordless is enabled',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      var safetyOpened = 0;
      var autoUnlockTapped = 0;

      Widget buildHome({
        required bool sameAccountPasswordless,
        required bool autoUnlockEnabled,
        required bool autoUnlockPasswordSet,
        bool isIncomingOnly = false,
        KapiDesktopNavSection initialSection =
            KapiDesktopNavSection.remoteControl,
      }) {
        return _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '124 562 959',
            password: 'secret',
            showOneTimePassword: true,
            passwordVisible: false,
            isIncomingOnly: isIncomingOnly,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            idController: IDTextEditingController(),
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () => safetyOpened++,
            showPasswordlessQuickEntry: true,
            sameAccountPasswordless: sameAccountPasswordless,
            autoUnlockEnabled: autoUnlockEnabled,
            autoUnlockPasswordSet: autoUnlockPasswordSet,
            onConfigureAutoUnlock: () => autoUnlockTapped++,
            onStartService: () {},
            onConnect: (_, __) {},
            initialSection: initialSection,
          ),
        );
      }

      // 1. When sameAccountPasswordless is ON (even with autoUnlockEnabled=false, e.g. Windows):
      // redundant sidebar `免密与安全` item is removed, main screen hides passwordless banner,
      // and sidebar `设置` item has zero amber dot.
      await tester.pumpWidget(buildHome(
        sameAccountPasswordless: true,
        autoUnlockEnabled: false,
        autoUnlockPasswordSet: false,
      ));
      expect(find.byKey(const Key('kapi_home_sidebar_passwordless_btn')),
          findsNothing);
      final settingsSidebarBtn =
          find.byKey(const Key('kapi_home_sidebar_settings_btn'));
      expect(settingsSidebarBtn, findsOneWidget);
      expect(find.byKey(const Key('kapi_home_passwordless_row')), findsNothing);
      final settingsBtnDot = find.descendant(
        of: settingsSidebarBtn,
        matching: find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).shape == BoxShape.circle,
        ),
      );
      expect(settingsBtnDot, findsNothing);

      // 2. When sameAccountPasswordless is OFF -> shows compact setup banner & amber dot on Settings.
      await tester.pumpWidget(buildHome(
        sameAccountPasswordless: false,
        autoUnlockEnabled: false,
        autoUnlockPasswordSet: false,
      ));
      expect(find.byKey(const Key('kapi_home_passwordless_row')),
          findsOneWidget);
      expect(settingsBtnDot, findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_home_auto_unlock_btn')));
      expect(autoUnlockTapped, 1);
      expect(safetyOpened, 0);
      expect(tester.takeException(), isNull);

      // 3. Incoming-only narrow (280px) card renders cleanly with zero overflow.
      await tester.pumpWidget(buildHome(
        sameAccountPasswordless: true,
        autoUnlockEnabled: false,
        autoUnlockPasswordSet: false,
        isIncomingOnly: true,
      ));
      expect(find.byKey(const Key('kapi_home_passwordless_row')),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'UU Master-Detail workspace hides remote IDs, shows sidebar session count badges, and manages multi-device disconnect & connect modes',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      final futureExp = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 5))
          .toIso8601String();

      final macEntry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '20108820',
          'hostname': "Yomi's iMac",
          'platform': 'macOS',
          'online': true,
        }),
        sourceTab: PeerTabIndex.ab,
        tag: '',
        online: true,
        canShare: true,
        canRename: true,
      );
      final winEntry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '484637620',
          'hostname': 'powerpc',
          'platform': 'Windows',
          'online': true,
        }),
        sourceTab: PeerTabIndex.ab,
        tag: '',
        online: true,
        isSelf: true,
      );

      final sessionsMap = <String, List<KapiActiveSessionInfo>>{
        '20108820': [
          KapiActiveSessionInfo(
            connId: 'boot-11',
            isSelfAccount: true,
            isOwnerControlled: true,
            controllerPeerId: '777000111',
            controllerName: 'MacBook Pro',
            controllerPlatform: 'macOS',
            privacyActive: true,
            expiresAt: futureExp,
          ),
          KapiActiveSessionInfo(
            connId: 'boot-12',
            isSelfAccount: true,
            isOwnerControlled: true,
            controllerPeerId: '888000222',
            controllerName: 'iPhone 16 Pro',
            controllerPlatform: 'iOS',
            viewOnly: true,
            expiresAt: futureExp,
          ),
        ],
      };

      KapiJoinMode? lastJoinMode;
      bool? lastForceTakeover;
      String? lastDisconnectConnId;
      bool? lastDisconnectAll;

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '484 637 620',
            password: 'secret',
            showOneTimePassword: false,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            isLoggedIn: true,
            accountDisplayName: 'miyongpeng',
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            idController: IDTextEditingController(),
            myDevices: [winEntry, macEntry],
            myPeerId: '484637620',
            sessionsForPeer: (id) => sessionsMap[id] ?? const [],
            onConnectPeerEntry: (
              entry, {
              bool isFileTransfer = false,
              KapiJoinMode? joinMode,
              bool forceTakeover = false,
              bool promptIfBusy = true,
            }) async {
              lastJoinMode = joinMode;
              lastForceTakeover = forceTakeover;
            },
            onDisconnectPeerSession: (
              peerId, {
              String? connId,
              bool all = false,
            }) async {
              lastDisconnectConnId = connId;
              lastDisconnectAll = all;
              return true;
            },
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () {},
            showPasswordlessQuickEntry: true,
            sameAccountPasswordless: true,
            onStartService: () {},
            onConnect: (_, __) {},
          ),
          size: const Size(1024, 680),
        ),
      );
      await tester.pumpAndSettle();

      // Zero 9-digit remote IDs displayed anywhere on the clean UU workspace.
      expect(find.textContaining('20 108 820'), findsNothing);
      expect(find.textContaining('484 637 620'), findsNothing);

      // Sidebar shows direct device list + [2] session count badge on Yomi's iMac.
      expect(find.byKey(const Key('kapi_sidebar_peer_20108820')), findsOneWidget);
      expect(find.byKey(const Key('kapi_sidebar_peer_sessions_20108820')),
          findsOneWidget);
      expect(find.text('2'), findsOneWidget);

      // Auto-selected non-self online device renders detail banner with both live sessions.
      expect(find.byKey(const Key('kapi_detail_active_sessions_banner')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_detail_session_row_boot-11')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_detail_session_row_boot-12')),
          findsOneWidget);

      // Per-session disconnect and disconnect-all trigger callbacks accurately.
      await tester.tap(find.byKey(const Key('kapi_detail_disconnect_one_boot-12')));
      expect(lastDisconnectConnId, 'boot-12');
      expect(lastDisconnectAll, isFalse);

      await tester.tap(find.byKey(const Key('kapi_detail_disconnect_all_btn')));
      expect(lastDisconnectAll, isTrue);

      // Hero stage offers Force Takeover, Co-Connect, and View-Only directly.
      await tester.tap(find.byKey(const Key('kapi_detail_force_takeover_btn')));
      expect(lastJoinMode, KapiJoinMode.takeover);
      expect(lastForceTakeover, isTrue);

      await tester.tap(find.byKey(const Key('kapi_detail_co_connect_btn')));
      expect(lastJoinMode, KapiJoinMode.coConnect);
      expect(lastForceTakeover, isFalse);

      await tester.tap(find.byKey(const Key('kapi_detail_view_only_btn')));
      expect(lastJoinMode, KapiJoinMode.viewOnly);

      expect(tester.takeException(), isNull);
    });

    test(
        'Demo 3 custom desktop peer ordering preserves self & pinned favorite tiers',
        () {
      final peers = [
        (id: '100', isSelf: true, isFav: false),
        (id: '200', isSelf: false, isFav: true),
        (id: '300', isSelf: false, isFav: true),
        (id: '400', isSelf: false, isFav: false),
        (id: '500', isSelf: false, isFav: false),
      ];

      final ordered = applyKapiDesktopCustomPeerOrder(
        peers,
        idOf: (p) => p.id,
        tierOf: (p) => p.isSelf ? 0 : (p.isFav ? 1 : 2),
        savedOrder: const ['500', '300', '200', '400'],
      );
      expect(
        ordered.map((e) => e.id).toList(),
        ['100', '300', '200', '500', '400'],
      );

      final swapped = reorderKapiDesktopPeerIds(
        currentIds: const ['100', '300', '200', '500', '400'],
        draggedId: '400',
        targetId: '500',
      );
      expect(swapped, ['100', '300', '200', '400', '500']);
    });

    testWidgets(
        'Demo 3 renders desktop thumbnail grid cards without star pin and mobile-aligned compact horizontal cards',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      final entries = [
        KapiPeerEntry(
          peer: Peer.fromJson({
            'id': '529104882',
            'hostname': 'Mac-Studio',
            'alias': '办公室 Mac Studio',
            'platform': 'macOS',
          })..online = true,
          sourceTab: PeerTabIndex.ab,
          tag: '同账号免密',
          online: true,
        ),
        KapiPeerEntry(
          peer: Peer.fromJson({
            'id': '884210931',
            'hostname': 'Win-Workstation',
            'alias': '公司台式机 Win11',
            'platform': 'Windows',
          })..online = true,
          sourceTab: PeerTabIndex.ab,
          tag: '同账号免密',
          online: true,
        ),
      ];

      // Grid mode shows thumbnail preview and omits removed star button.
      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [KapiPeerTabKind.myDevices, KapiPeerTabKind.shared],
            activeTab: KapiPeerTabKind.myDevices,
            tabCounts: const {
              KapiPeerTabKind.myDevices: 2,
              KapiPeerTabKind.shared: 0,
            },
            entries: entries,
            isGridView: true,
            onSelectTab: (_) {},
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () {},
            onConnect: (_) {},
            onAction: (_, __) {},
          ),
          size: const Size(760, 420),
        ),
      );
      expect(find.byKey(const Key('kapi_peer_thumb_529104882')), findsOneWidget);
      expect(find.byKey(const Key('kapi_peer_star_529104882')), findsNothing);
      expect(find.byKey(const Key('kapi_peer_star_884210931')), findsNothing);
      expect(find.text('2'), findsOneWidget);

      // Compact horizontal list mode renders mobile-aligned cards with thumbnails & zero overflow.
      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [KapiPeerTabKind.myDevices, KapiPeerTabKind.shared],
            activeTab: KapiPeerTabKind.myDevices,
            entries: entries,
            isGridView: false,
            onSelectTab: (_) {},
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () {},
            onConnect: (_) {},
            onAction: (_, __) {},
          ),
          size: const Size(760, 420),
        ),
      );
      expect(find.byKey(const Key('kapi_peers_list_view')), findsOneWidget);
      expect(find.byKey(const Key('kapi_peer_thumb_529104882')), findsOneWidget);
      expect(find.byKey(const Key('kapi_peer_thumb_884210931')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test(
        'shared tab excludes personal AB peers, self peer, and ownedByMe team peers',
        () {
      const personal = {'20108820', '360934354', '484637620'};
      const myCleanId = '360934354';

      // Personal device with or without spaces must be excluded from Shared Devices.
      expect(
        shouldExcludeFromKapiSharedTab(
          peerId: '20 108 820',
          ownedByMe: false,
          personalCleanIds: personal,
          myCleanId: myCleanId,
        ),
        isTrue,
      );
      // Self device must be excluded even if personal list is empty.
      expect(
        shouldExcludeFromKapiSharedTab(
          peerId: '360 934 354',
          ownedByMe: false,
          personalCleanIds: const {},
          myCleanId: myCleanId,
        ),
        isTrue,
      );
      // Team/group peer owned by current user must be excluded.
      expect(
        shouldExcludeFromKapiSharedTab(
          peerId: '999888777',
          ownedByMe: true,
          personalCleanIds: personal,
          myCleanId: myCleanId,
        ),
        isTrue,
      );
      // Empty ID excluded.
      expect(
        shouldExcludeFromKapiSharedTab(
          peerId: '   ',
          ownedByMe: false,
          personalCleanIds: personal,
          myCleanId: myCleanId,
        ),
        isTrue,
      );
      // Own team/group peer matching loginName excluded even before personal AB loads.
      expect(
        shouldExcludeFromKapiSharedTab(
          peerId: '777888999',
          ownedByMe: false,
          personalCleanIds: const {},
          myCleanId: myCleanId,
          peerLoginName: ' miyongpeng ',
          currentUserName: 'miyongpeng',
        ),
        isTrue,
      );
      // Colleague's shared device must be kept.
      expect(
        shouldExcludeFromKapiSharedTab(
          peerId: '555666777',
          ownedByMe: false,
          personalCleanIds: personal,
          myCleanId: myCleanId,
          peerLoginName: 'zhangyang',
          currentUserName: 'miyongpeng',
        ),
        isFalse,
      );
    });

    test(
        'collectKapiVisibleOnlinePeerIds combines active tab with sidebar my and shared devices',
        () {
      KapiPeerEntry entry(String id) => KapiPeerEntry(
            peer: Peer.fromJson({'id': id, 'hostname': id}),
            sourceTab: PeerTabIndex.ab,
            tag: '',
            online: false,
          );
      final ids = collectKapiVisibleOnlinePeerIds(
        activeEntries: [entry('20108820'), entry('   ')],
        sidebarMyDevices: [entry('20108820'), entry('360934354')],
        sidebarSharedDevices: [entry('555666777'), entry(' 888999000 ')],
      );
      expect(ids, {'20108820', '360934354', '555666777', '888999000'});
    });

    testWidgets(
        'UU sidebar shows favorite star badge only on favorited remote peers and self hides favorite actions',
        (tester) async {
      kapiTranslateOverride = (key) => key;
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);
      KapiPeerEntry? actionEntry;
      KapiPeerCardAction? actionKind;

      final selfEntry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '360934354',
          'hostname': '60282073m',
          'alias': "Yomi's Mac",
          'platform': 'Mac OS',
        })..online = true,
        sourceTab: PeerTabIndex.ab,
        tag: '本机',
        online: true,
        isSelf: true,
        canRename: true,
      );
      final remoteEntryA = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '20108820',
          'hostname': '60237314m',
          'alias': "Yomi's iMac",
          'platform': 'Mac OS',
        })..online = true,
        sourceTab: PeerTabIndex.ab,
        tag: '同账号免密',
        online: true,
        isSelf: false,
      );
      final regularEntry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '484637620',
          'hostname': 'powerpc',
          'alias': 'powerpc',
          'platform': 'Windows',
        })..online = true,
        sourceTab: PeerTabIndex.ab,
        tag: '同账号免密',
        online: true,
        isSelf: false,
      );

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: '',
            showOneTimePassword: false,
            approveMode: 'password',
            verificationMethod: kUsePermanentPassword,
            permanentPasswordSet: true,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            isLoggedIn: true,
            accountDisplayName: 'miyongpeng',
            myDevices: [selfEntry, remoteEntryA, regularEntry],
            sharedDevices: const [],
            idController: idController,
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () {},
            onStartService: () {},
            onConnect: (_, __) {},
            onPeerEntryAction: (entry, action) async {
              actionEntry = entry;
              actionKind = action;
            },
          ),
          size: const Size(900, 620),
        ),
      );

      // Favorites UI is completely removed from sidebar, header, action strip, and More menu.
      expect(find.byKey(const Key('kapi_sidebar_peer_fav_20108820')),
          findsNothing);
      expect(find.byKey(const Key('kapi_sidebar_peer_fav_360934354')),
          findsNothing);
      expect(find.byKey(const Key('kapi_sidebar_peer_fav_484637620')),
          findsNothing);

      // Tap self -> file/view buttons are disabled, and More menu omits favorites.
      await tester.tap(find.byKey(const Key('kapi_sidebar_peer_360934354')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_header_fav_toggle_360934354')),
          findsNothing);
      expect(find.byKey(const Key('kapi_detail_action_favorite')), findsNothing);
      final fileInk = tester
          .widget<InkWell>(find.byKey(const Key('kapi_detail_action_file')));
      expect(fileInk.onTap, isNull);
      final viewInk = tester.widget<InkWell>(
          find.byKey(const Key('kapi_detail_action_view_only')));
      expect(viewInk.onTap, isNull);
      await tester.tap(find.byKey(const Key('kapi_detail_action_more')));
      await tester.pumpAndSettle();
      expect(find.text('Favorite'), findsNothing);
      expect(find.text('Unfavorite'), findsNothing);
      expect(find.text('Rename'), findsOneWidget);
      // Dismiss popup menu.
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // Tap remote peer -> header also has no star toggle and More menu omits favorites.
      await tester.tap(find.byKey(const Key('kapi_sidebar_peer_20108820')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_header_fav_toggle_20108820')),
          findsNothing);
      expect(find.byKey(const Key('kapi_detail_action_favorite')), findsNothing);
      expect(actionEntry, isNull);
      expect(actionKind, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'UU sidebar supports unrestricted vertical drag-reorder across all non-self peers without redundant moveUp/moveDown in More menu',
        (tester) async {
      kapiTranslateOverride = (key) => key;
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);
      final myReorders = <(String, String)>[];
      final sharedReorders = <(String, String)>[];
      final actions = <(String, KapiPeerCardAction)>[];

      KapiPeerEntry makePeer(
        String id,
        String alias, {
        bool isSelf = false,
      }) =>
          KapiPeerEntry(
            peer: Peer.fromJson({
              'id': id,
              'hostname': alias,
              'alias': alias,
              'platform': 'Mac OS',
            })..online = true,
            sourceTab: PeerTabIndex.ab,
            tag: isSelf ? '本机' : '同账号免密',
            online: true,
            isSelf: isSelf,
          );

      final selfEntry = makePeer('360934354', "Yomi's Mac", isSelf: true);
      final peerA = makePeer('20108820', "Yomi's iMac");
      final regA = makePeer('484637620', 'MBP M1');
      final regB = makePeer('999888777', 'powerpc');
      final sharedA = makePeer('555111222', 'Colleague A');
      final sharedB = makePeer('555333444', 'Colleague B');

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: '',
            showOneTimePassword: false,
            approveMode: 'password',
            verificationMethod: kUsePermanentPassword,
            permanentPasswordSet: true,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            isLoggedIn: true,
            accountDisplayName: 'miyongpeng',
            myDevices: [selfEntry, peerA, regA, regB],
            sharedDevices: [sharedA, sharedB],
            idController: idController,
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () {},
            onStartService: () {},
            onConnect: (_, __) {},
            onReorderMyDevices: (dragged, target) =>
                myReorders.add((dragged, target)),
            onReorderSharedDevices: (dragged, target) =>
                sharedReorders.add((dragged, target)),
            onPeerEntryAction: (entry, action) async {
              actions.add((entry.peer.id, action));
            },
          ),
          size: const Size(960, 640),
        ),
      );

      // 1. Direct vertical drag of regB onto regA triggers myDevices reorder.
      final regBPos =
          tester.getCenter(find.byKey(const Key('kapi_sidebar_peer_999888777')));
      final regAPos =
          tester.getCenter(find.byKey(const Key('kapi_sidebar_peer_484637620')));
      await tester.dragFrom(regBPos, regAPos - regBPos);
      await tester.pumpAndSettle();
      expect(myReorders, [('999888777', '484637620')]);
      expect(sharedReorders, isEmpty);

      // 2. Dragging regB onto first non-self peer (peerA) succeeds with no favorite barrier.
      final peerAPos =
          tester.getCenter(find.byKey(const Key('kapi_sidebar_peer_20108820')));
      await tester.dragFrom(regBPos, peerAPos - regBPos);
      await tester.pumpAndSettle();
      expect(myReorders, [('999888777', '484637620'), ('999888777', '20108820')]);

      // 2b. Dragging onto self is still rejected (self stays pinned at top).
      final selfPos =
          tester.getCenter(find.byKey(const Key('kapi_sidebar_peer_360934354')));
      await tester.dragFrom(regBPos, selfPos - regBPos);
      await tester.pumpAndSettle();
      expect(myReorders.length, 2);

      // 3. Dragging myDevices peer onto sharedDevices peer is rejected (cross-section).
      final sharedAPos =
          tester.getCenter(find.byKey(const Key('kapi_sidebar_peer_555111222')));
      await tester.dragFrom(regBPos, sharedAPos - regBPos);
      await tester.pumpAndSettle();
      expect(myReorders.length, 2);
      expect(sharedReorders, isEmpty);

      // 4. Dragging within sharedDevices works independently.
      final sharedBPos =
          tester.getCenter(find.byKey(const Key('kapi_sidebar_peer_555333444')));
      await tester.dragFrom(sharedBPos, sharedAPos - sharedBPos);
      await tester.pumpAndSettle();
      expect(sharedReorders, [('555333444', '555111222')]);

      // 5. Single tap on draggable sidebar row selects it cleanly and More menu omits redundant Move up/Move down items.
      await tester.tap(find.byKey(const Key('kapi_sidebar_peer_999888777')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kapi_detail_action_more')));
      await tester.pumpAndSettle();
      expect(find.text('Move up'), findsNothing);
      expect(find.text('Move down'), findsNothing);
      expect(find.text('上移一位'), findsNothing);
      expect(find.text('下移一位'), findsNothing);
      expect(actions, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Sidebar shows 本机 badge on pinned self row, full minor version bar, and switches right pane seamlessly to embedded 3-tab Settings',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      addTearDown(() => kapiTranslateOverride = null);
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);
      var aboutOpened = 0;
      var legacySettingsCalled = 0;

      final selfEntry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '360934354',
          'hostname': '60282073m',
          'alias': "Yomi's Mac",
          'platform': 'Mac OS',
        })..online = true,
        sourceTab: PeerTabIndex.ab,
        tag: '本机',
        online: true,
        isSelf: true,
      );
      final remoteEntry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '20108820',
          'hostname': '60237314m',
          'alias': "Yomi's iMac",
          'platform': 'Mac OS',
        })..online = true,
        sourceTab: PeerTabIndex.ab,
        tag: '同账号免密',
        online: true,
        isSelf: false,
      );

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: '',
            showOneTimePassword: false,
            approveMode: 'password',
            verificationMethod: kUsePermanentPassword,
            permanentPasswordSet: true,
            passwordVisible: false,
            isIncomingOnly: false,
            isOutgoingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            isLoggedIn: true,
            accountDisplayName: 'miyongpeng',
            myDevices: [selfEntry, remoteEntry],
            sharedDevices: const [],
            idController: idController,
            currentVersion: '1.5.3-kapi.25',
            hasAppUpdate: false,
            onOpenAboutUpdate: () => aboutOpened++,
            embeddedSettingsBuilder: (ctx, tab) => Center(
              child: Text('EMBEDDED_${tab.name}'),
            ),
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () => legacySettingsCalled++,
            onOpenSafetySettings: () {},
            onStartService: () {},
            onConnect: (_, __) {},
          ),
          size: const Size(960, 640),
        ),
      );

      // 1. Self badge shown ONLY on self row in sidebar; zero duplicate Passwordless sidebar item.
      expect(find.byKey(const Key('kapi_sidebar_peer_self_360934354')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_sidebar_peer_self_20108820')),
          findsNothing);
      expect(find.byKey(const Key('kapi_home_sidebar_passwordless_btn')),
          findsNothing);
      expect(find.text('关于与更新'), findsNothing);

      // 2. Bottom-left version bar displays FULL minor version and invokes About/Update modal.
      expect(find.byKey(const Key('kapi_sidebar_version_bar')), findsOneWidget);
      expect(find.text('v1.5.3-kapi.25'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_sidebar_version_bar')));
      expect(aboutOpened, 1);

      // 3. Tapping Settings switches right pane in-place (never calls legacy tab onOpenSettings).
      await tester.tap(find.byKey(const Key('kapi_home_sidebar_settings_btn')));
      await tester.pumpAndSettle();
      expect(legacySettingsCalled, 0);
      expect(find.byKey(const Key('kapi_embedded_settings_body')), findsOneWidget);
      expect(find.text('EMBEDDED_safety'), findsOneWidget);
      expect(find.byKey(const Key('kapi_settings_tab_safety')), findsOneWidget);
      expect(find.byKey(const Key('kapi_settings_tab_general')), findsOneWidget);
      expect(find.byKey(const Key('kapi_settings_tab_display')), findsOneWidget);

      // Switch tabs cleanly inside the same right pane while sidebar stays visible.
      await tester.tap(find.byKey(const Key('kapi_settings_tab_general')));
      await tester.pumpAndSettle();
      expect(find.text('EMBEDDED_general'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_settings_tab_display')));
      await tester.pumpAndSettle();
      expect(find.text('EMBEDDED_display'), findsOneWidget);

      // 4. Tapping any sidebar device returns directly to that device view.
      await tester.tap(find.byKey(const Key('kapi_sidebar_peer_20108820')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_embedded_settings_body')), findsNothing);
      expect(find.text("Yomi's iMac"), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Desktop detail More menu and All Devices card menu both expose persistent device ID copy row for renamed peers',
        (tester) async {
      final actions = <(String, KapiPeerCardAction)>[];
      final idController = IDTextEditingController(text: '');
      final renamedMac = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '20108820',
          'alias': 'Office Mac Studio',
          'hostname': 'Mac-Studio',
          'platform': 'macOS',
        }),
        sourceTab: PeerTabIndex.ab,
        tag: '',
        online: true,
        canShare: true,
        canRename: true,
      );
      final readOnlyShared = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '484637620',
          'alias': 'QA Windows Box',
          'hostname': 'WIN-QA',
          'platform': 'Windows',
        }),
        sourceTab: PeerTabIndex.group,
        tag: '',
        online: true,
        canRename: false,
        canRemove: false,
      );

      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: '',
            showOneTimePassword: false,
            approveMode: 'password',
            verificationMethod: kUsePermanentPassword,
            permanentPasswordSet: true,
            passwordVisible: false,
            isOutgoingOnly: false,
            isIncomingOnly: false,
            disableSettings: false,
            serviceStopped: false,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            isLoggedIn: true,
            accountDisplayName: 'miyongpeng',
            idController: idController,
            myDevices: [renamedMac],
            sharedDevices: [readOnlyShared],
            onPeerEntryAction: (entry, action) async {
              actions.add((entry.peer.id, action));
            },
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () {},
            onStartService: () {},
            onConnect: (_, __) {},
          ),
          size: const Size(960, 640),
        ),
      );

      // 1. Detail view of renamed peer: More menu shows persistent formatted ID row at top.
      await tester.tap(find.byKey(const Key('kapi_detail_action_more')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_detail_menu_item_copyId')), findsOneWidget);
      expect(find.text('20 108 820'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_detail_menu_item_copyId')));
      await tester.pumpAndSettle();
      expect(actions, [('20108820', KapiPeerCardAction.copyId)]);

      // 2. Even a read-only shared peer with no other actions still exposes More -> ID copy.
      await tester.tap(find.byKey(const Key('kapi_sidebar_peer_484637620')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kapi_detail_action_more')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_detail_menu_item_copyId')), findsOneWidget);
      expect(find.text('484 637 620'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_detail_menu_item_copyId')));
      await tester.pumpAndSettle();
      expect(actions.last, ('484637620', KapiPeerCardAction.copyId));

      // 3. All Devices card overflow menu also shows persistent ID row at top.
      final cardActions = <(String, KapiPeerCardAction)>[];
      await tester.pumpWidget(
        _wrapTheme(
          KapiDesktopPeersPanelContent(
            tabs: const [KapiPeerTabKind.myDevices],
            activeTab: KapiPeerTabKind.myDevices,
            entries: [renamedMac],
            isGridView: true,
            searchExpanded: false,
            searchQuery: '',
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onSelectTab: (_) {},
            onToggleViewMode: () {},
            onRefresh: () {},
            onConnect: (_) {},
            onAction: (entry, action) => cardActions.add((entry.peer.id, action)),
          ),
          size: const Size(860, 560),
        ),
      );
      await tester.tap(find.byKey(const Key('kapi_peer_menu_20108820')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_peer_menu_item_copyId')), findsOneWidget);
      expect(find.text('20 108 820'), findsWidgets);
      await tester.tap(find.byKey(const Key('kapi_peer_menu_item_copyId')));
      await tester.pumpAndSettle();
      expect(cardActions, [('20108820', KapiPeerCardAction.copyId)]);
      expect(tester.takeException(), isNull);
    });

    test('shouldAutoOpenKapiMacPermissionsModal opens once only for required macOS gaps', () {
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: true,
          isOutgoingOnly: false,
          hideHelpCards: false,
          needsInstallInApplications: false,
          hasMissingRequiredPermissions: true,
          alreadyShownBefore: false,
        ),
        isTrue,
      );
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: true,
          isOutgoingOnly: false,
          hideHelpCards: false,
          needsInstallInApplications: true,
          hasMissingRequiredPermissions: false,
          alreadyShownBefore: false,
        ),
        isTrue,
      );
      // Never re-opens once already shown.
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: true,
          isOutgoingOnly: false,
          hideHelpCards: false,
          needsInstallInApplications: true,
          hasMissingRequiredPermissions: true,
          alreadyShownBefore: true,
        ),
        isFalse,
      );
      // Optional-only gap (all required granted) does not auto-open.
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: true,
          isOutgoingOnly: false,
          hideHelpCards: false,
          needsInstallInApplications: false,
          hasMissingRequiredPermissions: false,
          alreadyShownBefore: false,
        ),
        isFalse,
      );
      // Windows / outgoing-only / hideHelpCards never auto-open.
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: false,
          isOutgoingOnly: false,
          hideHelpCards: false,
          needsInstallInApplications: false,
          hasMissingRequiredPermissions: true,
          alreadyShownBefore: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: true,
          isOutgoingOnly: true,
          hideHelpCards: false,
          needsInstallInApplications: false,
          hasMissingRequiredPermissions: true,
          alreadyShownBefore: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: true,
          isOutgoingOnly: false,
          isIncomingOnly: true,
          hideHelpCards: false,
          needsInstallInApplications: false,
          hasMissingRequiredPermissions: true,
          alreadyShownBefore: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoOpenKapiMacPermissionsModal(
          isMacOs: true,
          isOutgoingOnly: false,
          hideHelpCards: true,
          needsInstallInApplications: false,
          hasMissingRequiredPermissions: true,
          alreadyShownBefore: false,
        ),
        isFalse,
      );
    });

    testWidgets(
        'UU-aligned permissions modal orders Accessibility before Screen Recording, handles optional Input Monitoring, and fits narrow windows',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      var accTapped = 0;
      var screenTapped = 0;
      var inputTapped = 0;
      var closedCount = 0;

      // 1. Fresh state: Accessibility + Screen Recording ungranted -> UU order & Allow Control guides acc first.
      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiPermissionsDialogContent(
              brandName: 'KapiDesk',
              permissions: [
                KapiSystemPermissionItem(
                  id: 'screen',
                  label: '录屏与系统录音',
                  granted: false,
                  actionLabel: '去开启',
                  onAction: () => screenTapped++,
                ),
                KapiSystemPermissionItem(
                  id: 'acc',
                  label: '辅助功能',
                  granted: false,
                  actionLabel: '去开启',
                  onAction: () => accTapped++,
                ),
                KapiSystemPermissionItem(
                  id: 'input',
                  label: '输入监控',
                  granted: false,
                  actionLabel: '去开启',
                  onAction: () => inputTapped++,
                ),
              ],
              onRevealAppInFinder: () {},
              onClose: () => closedCount++,
            ),
          ),
          size: const Size(800, 600),
        ),
      );

      expect(find.text('系统权限配置'), findsOneWidget);
      expect(find.text('允许观看本设备屏幕'), findsOneWidget);
      expect(find.text('允许控制本设备'), findsOneWidget);
      expect(find.byKey(const Key('kapi_perms_spotlight')), findsOneWidget);
      expect(find.byKey(const Key('kapi_brand_logo_svg')), findsOneWidget);
      expect(find.text('可选'), findsOneWidget);

      // Accessibility row must render ABOVE Screen Recording (UU order).
      final accRect =
          tester.getRect(find.byKey(const Key('kapi_perm_action_acc')));
      final screenRect =
          tester.getRect(find.byKey(const Key('kapi_perm_action_screen')));
      expect(accRect.top, lessThan(screenRect.top));

      // Clicking "允许被控" while ungranted triggers the first missing required item (acc).
      await tester.tap(find.byKey(const Key('kapi_perms_confirm_btn')));
      expect(accTapped, 1);
      expect(screenTapped, 0);
      expect(inputTapped, 0);
      expect(closedCount, 0);

      // 2. When required (acc + screen) are granted, optional input does NOT block "允许被控".
      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiPermissionsDialogContent(
              brandName: 'KapiDesk',
              permissions: [
                KapiSystemPermissionItem(
                  id: 'screen',
                  label: '录屏与系统录音',
                  granted: true,
                  actionLabel: '去开启',
                  onAction: () => screenTapped++,
                ),
                KapiSystemPermissionItem(
                  id: 'acc',
                  label: '辅助功能',
                  granted: true,
                  actionLabel: '去开启',
                  onAction: () => accTapped++,
                ),
                KapiSystemPermissionItem(
                  id: 'input',
                  label: '输入监控',
                  granted: false,
                  actionLabel: '去开启',
                  onAction: () => inputTapped++,
                ),
              ],
              onClose: () => closedCount++,
            ),
          ),
          size: const Size(800, 600),
        ),
      );
      expect(find.text('已授权'), findsNWidgets(2));
      await tester.tap(find.byKey(const Key('kapi_perms_confirm_btn')));
      expect(closedCount, 1);

      // 3. Narrow 280px incoming-only window inside real Dialog with Finder reveal
      //    and optional Input Monitoring row must render cleanly in BOTH Zh and En.
      for (final isZhCase in [true, false]) {
        kapiTranslateOverride =
            (key) => isZhCase && key == 'Login' ? '登录' : key;
        await tester.pumpWidget(
          _wrapTheme(
            Dialog(
              backgroundColor: Colors.transparent,
              elevation: 0,
              insetPadding: const EdgeInsets.all(10),
              child: KapiPermissionsDialogContent(
                brandName: 'KapiDesk',
                permissions: [
                  KapiSystemPermissionItem(
                    id: 'acc',
                    label: isZhCase ? '辅助功能' : 'Accessibility',
                    granted: false,
                    actionLabel: isZhCase ? '去开启' : 'Configure',
                    onAction: () {},
                  ),
                  KapiSystemPermissionItem(
                    id: 'screen',
                    label: isZhCase ? '录屏与系统录音' : 'Screen Recording',
                    granted: true,
                    actionLabel: isZhCase ? '去开启' : 'Configure',
                    onAction: () {},
                  ),
                  KapiSystemPermissionItem(
                    id: 'input',
                    label: isZhCase ? '输入监控' : 'Input Monitoring',
                    granted: !isZhCase,
                    actionLabel: isZhCase ? '去开启' : 'Configure',
                    onAction: () {},
                  ),
                ],
                onRevealAppInFinder: () {},
                onClose: () {},
              ),
            ),
            size: const Size(280, 420),
          ),
        );
        expect(find.byKey(const Key('kapi_perms_spotlight')), findsNothing);
        expect(find.byKey(const Key('kapi_perms_reveal_app_btn')), findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      // 4. Outgoing-only mode (only optional Input Monitoring present): confirm guides input.
      var outgoingInputTapped = 0;
      var outgoingClosed = 0;
      kapiTranslateOverride = (key) => key;
      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiPermissionsDialogContent(
              brandName: 'KapiDesk',
              permissions: [
                KapiSystemPermissionItem(
                  id: 'input',
                  label: 'Input Monitoring',
                  granted: false,
                  actionLabel: 'Configure',
                  onAction: () => outgoingInputTapped++,
                ),
              ],
              onClose: () => outgoingClosed++,
            ),
          ),
          size: const Size(680, 600),
        ),
      );
      expect(find.text('Done'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_perms_confirm_btn')));
      expect(outgoingInputTapped, 1);
      expect(outgoingClosed, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'KapiBrandLogo renders mobile ring SVG on desktop sidebar and SSO dialogs, falling back for custom brands',
        (tester) async {
      final prevPureSsoTranslate = kapiPureSsoTranslateOverride;
      kapiPureSsoTranslateOverride = (key) => key;
      addTearDown(() => kapiPureSsoTranslateOverride = prevPureSsoTranslate);

      await tester.pumpWidget(
        _wrapTheme(
          Column(
            children: const [
              KapiBrandLogo(brandName: 'KapiDesk', size: 26),
              KapiBrandLogo(brandName: 'AcmeRemote', size: 26),
            ],
          ),
        ),
      );
      expect(find.byKey(const Key('kapi_brand_logo_svg')), findsOneWidget);
      expect(find.text('A'), findsOneWidget);
      expect(find.text('K'), findsNothing);

      // Desktop SSO dialog uses KapiBrandLogo SVG rather than letter K.
      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiSsoLoginDialogContent(
              brandName: 'KapiDesk',
              providers: const [
                KapiOidcProvider(op: 'oidc/feishu', displayName: 'Feishu'),
              ],
              isLoadingOptions: false,
              onSelectProvider: (_) {},
              onCancelAuth: () {},
              onRetryLoad: () {},
              onClose: () {},
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('kapi_brand_logo_svg')), findsOneWidget);
      expect(find.text('K'), findsNothing);

      // Shared Pure SSO dialog also uses KapiBrandLogo SVG.
      await tester.pumpWidget(
        _wrapTheme(
          Center(
            child: KapiPureSsoDialogContent(
              brandName: 'KapiDesk',
              providers: const [
                KapiPureSsoProvider(op: 'oidc/feishu', displayName: 'Feishu'),
              ],
              isLoadingOptions: false,
              onSelectProvider: (_) {},
              onCancelAuth: () {},
              onRetryLoad: () {},
              onClose: () {},
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('kapi_brand_logo_svg')), findsOneWidget);
      expect(find.text('K'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
