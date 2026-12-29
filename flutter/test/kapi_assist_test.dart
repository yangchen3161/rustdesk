import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_assist_widgets.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_home_view.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_sso_login.dart';
import 'package:flutter_hbb/models/kapi_assist_service.dart';
import 'package:flutter_hbb/models/kapi_client_bootstrap.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_test/flutter_test.dart';

const String _testPubKey = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

Widget _wrap(Widget child, {Size size = const Size(1100, 760)}) {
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
    kapiTranslateOverride = (key) {
      if (key == 'Login') return '登录';
      if (key == 'Configure') return '配置';
      return key;
    };
  });

  tearDown(() {
    kapiTranslateOverride = null;
  });

  group('Assist code normalization & validation', () {
    test('normalizes whitespace, dashes, lowercase and rejects invalid alphabet',
        () {
      expect(normalizeKapiAssistCode('kp48-92tx'), 'KP4892TX');
      expect(normalizeKapiAssistCode('  kp 48 - 92 tx  '), 'KP4892TX');
      expect(formatKapiAssistCode('kp4892tx'), 'KP48-92TX');
      expect(isValidKapiAssistCode('KP48-92TX'), isTrue);

      // Ambiguous characters (0, 1, I, O) and wrong lengths must fail.
      expect(normalizeKapiAssistCode('KP48-92T0'), '');
      expect(normalizeKapiAssistCode('KP48-92T1'), '');
      expect(normalizeKapiAssistCode('KP48-92TI'), '');
      expect(normalizeKapiAssistCode('KP48-92TO'), '');
      expect(normalizeKapiAssistCode('KP48-92T'), '');
      expect(isValidKapiAssistCode('BAD'), isFalse);
    });
  });

  group('KapiAssistService guest redeem, polling, leave & teardown safety', () {
    test(
        'redeem on empty unconfigured client applies client_config via kKapiBootstrapApiServer and tears down cleanly on 401',
        () async {
      var globalOptionsJson = '{}';
      final localOptions = <String, String>{};
      var closedWindows = 0;
      var now = DateTime.utc(2026, 12, 29, 9, 0, 0);
      final requests = <String>[];
      var statusCodeToReturn = 200;

      final svc = KapiAssistService(
        apiBaseUrlProvider: () async => '',
        readOptionsJson: () => globalOptionsJson,
        writeOptionsJson: (json) async => globalOptionsJson = json,
        readLocalOption: (key) => localOptions[key] ?? '',
        writeLocalOption: (key, val) async {
          if (val.isEmpty) {
            localOptions.remove(key);
          } else {
            localOptions[key] = val;
          }
        },
        closeRemoteWindows: () async => closedWindows++,
        isEmployeeLoggedInProvider: () =>
            (localOptions['access_token'] ?? '').isNotEmpty,
        nowProvider: () => now,
        requestOverride: (method, uri, {headers, body}) async {
          requests.add('$method ${uri.toString()}');
          if (uri.path == '/api/assist/redeem') {
            expect(headers?['Authorization'], isNull);
            return KapiAssistHttpResponse(
              200,
              jsonEncode({
                'assist_id': 'assist-1',
                'direction': kAssistDirectionEmployeeToGuest,
                'creator_username': 'alice',
                'creator_display_name': 'Alice',
                'target_peer_id': '',
                'target_device_name': '',
                'expires_at': '2026-12-29T10:00:00Z',
                'guest_token': 'tok-guest-secret',
                'client_config': {
                  'id_server': 'uu.kapi.work',
                  'relay_server': 'uu.kapi.work',
                  'key': _testPubKey,
                  'api_server': kKapiBootstrapApiServer,
                  'ice_servers': 'stun:uu.kapi.work:21116',
                  'direct_server': 'N',
                  'enable_remote_restart': 'N',
                },
              }),
            );
          }
          if (uri.path == '/api/assist/status') {
            expect(headers?['Authorization'], 'Bearer tok-guest-secret');
            if (statusCodeToReturn == 401) {
              return const KapiAssistHttpResponse(
                  401, '{"error":"Unauthorized"}');
            }
            return KapiAssistHttpResponse(
              200,
              jsonEncode({
                'active': true,
                'assist_id': 'assist-1',
                'direction': kAssistDirectionEmployeeToGuest,
                'creator_username': 'alice',
                'creator_display_name': 'Alice',
                'expires_at': '2026-12-29T10:00:00Z',
              }),
            );
          }
          return const KapiAssistHttpResponse(404, '{"error":"not found"}');
        },
      );

      final session = await svc.redeemCode(
        code: 'kp48-92tx',
        peerId: '328 247 367',
        uuid: 'guest-uuid-b64',
        hostname: 'VendorPC',
        os: 'Windows',
      );
      expect(requests.first, 'POST $kKapiBootstrapApiServer/api/assist/redeem');
      expect(session.assistId, 'assist-1');
      expect(localOptions[kOptionKapiAssistToken], 'tok-guest-secret');
      expect(localOptions['access_token'], isNull);
      expect(localOptions[kOptionKapiAssistSession], isNot(contains('KP48')));
      expect(localOptions[kOptionKapiAssistSession],
          isNot(contains('tok-guest-secret')));

      final writtenOpts =
          Map<String, dynamic>.from(jsonDecode(globalOptionsJson) as Map);
      expect(writtenOpts['custom-rendezvous-server'], 'uu.kapi.work');
      expect(writtenOpts['key'], _testPubKey);
      expect(writtenOpts['api-server'], kKapiBootstrapApiServer);

      // Active poll returns true.
      expect(await svc.pollGuestStatus(), isTrue);
      expect(closedWindows, 0);

      // Server returns 401 -> closes active remote windows and clears temporary options.
      statusCodeToReturn = 401;
      expect(await svc.pollGuestStatus(), isFalse);
      expect(closedWindows, 1);
      expect(svc.guestSessionNotifier.value, isNull);
      expect(localOptions[kOptionKapiAssistToken], isNull);
      expect(localOptions[kOptionKapiAssistSession], isNull);

      final cleanedOpts =
          Map<String, dynamic>.from(jsonDecode(globalOptionsJson) as Map);
      expect(cleanedOpts['custom-rendezvous-server'], isNull);
      expect(cleanedOpts['relay-server'], isNull);
      expect(cleanedOpts['key'], isNull);
      expect(cleanedOpts['api-server'], isNull);
    });

    test('teardown triggers on local expiry and preserves third-party server or employee SSO',
        () async {
      final session = const KapiGuestAssistSession(
        assistId: 'assist-2',
        direction: kAssistDirectionGuestToEmployee,
        creatorDisplayName: 'Bob',
        targetPeerId: '100001',
        targetDeviceName: 'BobMac',
        expiresAt: '2026-12-29T10:00:00Z',
        provisionedIdServer: 'uu.kapi.work',
        provisionedApiServer: kKapiBootstrapApiServer,
      );

      // Employee logged in -> NEVER wipes company server options.
      expect(
        computeGuestAssistTeardownOptions(
          currentOptions: {
            'custom-rendezvous-server': 'uu.kapi.work',
            'key': _testPubKey,
            'api-server': kKapiBootstrapApiServer,
          },
          session: session,
          isEmployeeLoggedIn: true,
        ),
        isNull,
      );

      // User manually switched to a third-party server -> NEVER wipes it.
      expect(
        computeGuestAssistTeardownOptions(
          currentOptions: {
            'custom-rendezvous-server': 'selfhost.example.org',
            'key': 'other-key',
          },
          session: session,
          isEmployeeLoggedIn: false,
        ),
        isNull,
      );

      // Guest on provisioned server -> clears all provisioned server options (even yielding empty map).
      final cleaned = computeGuestAssistTeardownOptions(
        currentOptions: {
          'custom-rendezvous-server': 'uu.kapi.work',
          'relay-server': 'uu.kapi.work',
          'key': _testPubKey,
          'api-server': kKapiBootstrapApiServer,
          'ice-servers': 'stun:uu.kapi.work:21116',
        },
        session: session,
        isEmployeeLoggedIn: false,
      );
      expect(cleaned, isNotNull);
      expect(cleaned, isEmpty);

      // Offline expiry triggers local teardown without network calls.
      var closed = 0;
      var netCalls = 0;
      var globalOptionsJson = jsonEncode({
        'custom-rendezvous-server': 'uu.kapi.work',
        'key': _testPubKey,
      });
      final localOptions = <String, String>{
        kOptionKapiAssistToken: 'tok-exp',
        kOptionKapiAssistSession: jsonEncode(session.toJson()),
      };
      final svc = KapiAssistService(
        readOptionsJson: () => globalOptionsJson,
        writeOptionsJson: (j) async => globalOptionsJson = j,
        readLocalOption: (k) => localOptions[k] ?? '',
        writeLocalOption: (k, v) async =>
            v.isEmpty ? localOptions.remove(k) : localOptions[k] = v,
        closeRemoteWindows: () async => closed++,
        isEmployeeLoggedInProvider: () => false,
        nowProvider: () => DateTime.utc(2026, 12, 29, 10, 0, 5),
        requestOverride: (m, u, {headers, body}) async {
          netCalls++;
          return const KapiAssistHttpResponse(200, '{}');
        },
      );
      expect(await svc.loadPersistedGuestSession(), isNull);
      expect(netCalls, 0);
      expect(closed, 1);
      expect(jsonDecode(globalOptionsJson), isEmpty);
    });

    test('SSO login completion clears leftover guest assist session without wiping server options',
        () async {
      var clearedGuest = false;
      String? savedToken;
      final ok = await completeKapiDesktopSsoAuthBody(
        {'access_token': 'emp-jwt', 'type': 'access_token'},
        parseAuthBody: (_) => LoginResponse(
          access_token: 'emp-jwt',
          type: HttpType.kAuthResTypeToken,
        ),
        persistAccessToken: (tok) async => savedToken = tok,
        applyTrustPayload: (_) async {},
        applyClientConfig: (_) async => true,
        clearGuestAssistSession: () async => clearedGuest = true,
      );
      expect(ok, isTrue);
      expect(savedToken, 'emp-jwt');
      expect(clearedGuest, isTrue);
    });
  });

  group('SSO cancel api-server rollback', () {
    test('clears ephemeral api-server when user cancels SSO dialog on fresh install',
        () async {
      final opts = <String, String>{
        'api-server': kKapiMacDefaultApiServer,
      };
      final local = <String, String>{
        kOptionKapiMacApiServerInit: 'Y',
      };
      final rolledBack = await rollbackEphemeralSsoApiServerIfCancelled(
        wroteEphemeralApiServer: true,
        loginSucceeded: false,
        readOption: (k) => opts[k] ?? '',
        writeOption: (k, v) async => v.isEmpty ? opts.remove(k) : opts[k] = v,
        readLocalOption: (k) => local[k] ?? '',
        writeLocalOption: (k, v) async =>
            v.isEmpty ? local.remove(k) : local[k] = v,
      );
      expect(rolledBack, isTrue);
      expect(opts['api-server'], isNull);
      expect(local[kOptionKapiMacApiServerInit], isNull);
    });

    test('does not clear api-server when login succeeded or custom server exists',
        () async {
      final opts = <String, String>{
        'api-server': kKapiMacDefaultApiServer,
        'custom-rendezvous-server': 'uu.kapi.work',
      };
      final rolledBack = await rollbackEphemeralSsoApiServerIfCancelled(
        wroteEphemeralApiServer: true,
        loginSucceeded: false,
        readOption: (k) => opts[k] ?? '',
        writeOption: (k, v) async => v.isEmpty ? opts.remove(k) : opts[k] = v,
        readLocalOption: (_) => '',
        writeLocalOption: (_, __) async {},
      );
      expect(rolledBack, isFalse);
      expect(opts['api-server'], kKapiMacDefaultApiServer);
    });
  });

  group('Desktop UI widgets', () {
    testWidgets(
        'unconfigured desktop home overrides SvcStatus.connecting with 未登录（未连接） and offers dual CTA',
        (tester) async {
      var ssoTapped = 0;
      var assistTapped = 0;
      final idCtrl = IDTextEditingController();

      await tester.pumpWidget(_wrap(KapiDesktopHomeContent(
        serverId: '328 247 367',
        password: '',
        showOneTimePassword: false,
        passwordVisible: false,
        isIncomingOnly: false,
        isOutgoingOnly: false,
        disableSettings: false,
        isLoggedIn: false,
        hasConfiguredServer: false,
        serviceStopped: false,
        serviceStatus: SvcStatus.connecting,
        systemError: '',
        idController: idCtrl,
        onOpenSsoLogin: () => ssoTapped++,
        onOpenAssistCodeDialog: () => assistTapped++,
        onCopyId: () {},
        onCopyPassword: () {},
        onTogglePasswordVisible: () {},
        onRefreshPassword: () {},
        onOpenSettings: () {},
        onOpenSafetySettings: () {},
        onStartService: () {},
        onConnect: (_, __) {},
      )));

      expect(find.text('未登录（未连接）'), findsWidgets);
      expect(find.byKey(const Key('kapi_home_unconfigured_card')), findsOneWidget);
      expect(find.byKey(const Key('kapi_home_sidebar_assist_code_btn')),
          findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_home_unconfigured_sso_btn')));
      await tester
          .tap(find.byKey(const Key('kapi_home_unconfigured_assist_btn')));
      expect(ssoTapped, 1);
      expect(assistTapped, 1);
      idCtrl.dispose();
    });

    testWidgets(
        'KapiGuestAssistBanner shows countdown, 1-click connect for guest_to_employee, and leave button',
        (tester) async {
      String? connectedTarget;
      var left = 0;
      final now = DateTime.utc(2026, 12, 29, 9, 10, 0);
      await tester.pumpWidget(_wrap(KapiGuestAssistBanner(
        session: const KapiGuestAssistSession(
          assistId: 'a-g2e',
          direction: kAssistDirectionGuestToEmployee,
          creatorDisplayName: 'Alice',
          targetPeerId: '100001',
          targetDeviceName: 'AliceMac',
          expiresAt: '2026-12-29T09:40:00Z',
          provisionedIdServer: 'uu.kapi.work',
          provisionedApiServer: kKapiBootstrapApiServer,
        ),
        nowProvider: () => now,
        onConnectTarget: (id) => connectedTarget = id,
        onLeave: () => left++,
      )));

      expect(find.byKey(const Key('kapi_guest_assist_banner')), findsOneWidget);
      expect(find.textContaining('30:00'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_guest_assist_connect_btn')));
      await tester.tap(find.byKey(const Key('kapi_guest_assist_leave_btn')));
      expect(connectedTarget, '100001');
      expect(left, 1);
    });

    testWidgets(
        'KapiEmployeeExternalAssistCard generates code, polls active guest, connects and revokes',
        (tester) async {
      final activeSessions = <Map<String, dynamic>>[];
      String? connectedGuest;
      final svc = KapiAssistService(
        apiBaseUrlProvider: () async => kKapiBootstrapApiServer,
        employeeHeadersProvider: () => {'Authorization': 'Bearer emp-tok'},
        requestOverride: (method, uri, {headers, body}) async {
          if (method == 'GET' && uri.path == '/api/assist/sessions') {
            return KapiAssistHttpResponse(200, jsonEncode(activeSessions));
          }
          if (method == 'POST' && uri.path == '/api/assist/sessions') {
            activeSessions.add({
              'id': 'sess-99',
              'direction': kAssistDirectionEmployeeToGuest,
              'status': 'active',
              'guest_peer_id': '328247367',
              'guest_hostname': 'GuestWin',
              'guest_os': 'Windows',
              'expires_at': '2026-12-29T10:00:00Z',
            });
            return KapiAssistHttpResponse(
              200,
              jsonEncode({
                'id': 'sess-99',
                'code': 'KP48-92TX',
                'direction': kAssistDirectionEmployeeToGuest,
                'status': 'pending',
                'expires_at': '2026-12-29T10:00:00Z',
              }),
            );
          }
          if (method == 'DELETE' && uri.path == '/api/assist/sessions/sess-99') {
            activeSessions.clear();
            return const KapiAssistHttpResponse(200, '{}');
          }
          return const KapiAssistHttpResponse(404, '{}');
        },
      );

      final myDev = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '100001',
          'hostname': 'MyMac',
          'platform': 'macOS',
        }),
        sourceTab: PeerTabIndex.ab,
        tag: '',
        online: true,
        isSelf: true,
      );

      await tester.pumpWidget(_wrap(SingleChildScrollView(
        child: KapiEmployeeExternalAssistCard(
          myDevices: [myDev],
          myPeerId: '100001',
          service: svc,
          onConnectGuest: (peerId) => connectedGuest = peerId,
        ),
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('kapi_assist_create_btn')));
      await tester.pumpAndSettle();

      expect(find.text('KP48-92TX'), findsOneWidget);
      expect(find.byKey(const Key('kapi_assist_connect_sess-99')),
          findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_assist_connect_sess-99')));
      expect(connectedGuest, '328247367');

      await tester.tap(find.byKey(const Key('kapi_assist_revoke_sess-99')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_assist_session_row_sess-99')),
          findsNothing);
    });
  });
}
