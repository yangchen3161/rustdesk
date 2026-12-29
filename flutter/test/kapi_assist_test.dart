import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/kapi_pure_sso_dialog.dart';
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

    test(
        'legacy rustdesk.com public hosts are treated as replaceable during bootstrap, SSO, and redeem',
        () async {
      expect(isKapiPublicRustDeskHost('rs-ny.rustdesk.com'), isTrue);
      expect(isKapiPublicRustDeskHost('https://admin.rustdesk.com'), isTrue);
      expect(isKapiPublicRustDeskHost('uu.kapi.work'), isFalse);

      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'rs-ny.rustdesk.com',
          currentApiServer: 'https://admin.rustdesk.com',
          initFlag: '',
          forceForExplicitLogin: true,
        ),
        kKapiMacDefaultApiServer,
      );
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: 'rs-ny.rustdesk.com',
          currentApiServer: 'https://admin.rustdesk.com',
          allowEmptyIdServer: true,
        ),
        kKapiBootstrapApiServer,
      );

      final updates = computeKapiClientBootstrapOptions(
        config: const KapiClientBootstrapConfig(
          idServer: 'uu.kapi.work',
          relayServer: 'relay.kapi.work',
          key: _testPubKey,
          apiServer: kKapiBootstrapApiServer,
        ),
        currentOptions: const {
          'custom-rendezvous-server': 'rs-ny.rustdesk.com',
          'relay-server': 'rs-ny.rustdesk.com:21117',
          'api-server': 'https://admin.rustdesk.com',
        },
        effectiveApiServer: kKapiBootstrapApiServer,
      );
      expect(updates['custom-rendezvous-server'], 'uu.kapi.work');
      expect(updates['relay-server'], 'relay.kapi.work');
      expect(updates['api-server'], kKapiBootstrapApiServer);
      expect(updates['key'], _testPubKey);
    });

    test(
        'redeem rejects genuine third-party custom server, leaves server-side session, and avoids ghost state',
        () async {
      var globalOptionsJson = jsonEncode({
        'custom-rendezvous-server': 'selfhost.example.org',
        'key': 'custom-key',
      });
      final localOptions = <String, String>{};
      final paths = <String>[];

      final svc = KapiAssistService(
        apiBaseUrlProvider: () async => '',
        readOptionsJson: () => globalOptionsJson,
        writeOptionsJson: (j) async => globalOptionsJson = j,
        readLocalOption: (k) => localOptions[k] ?? '',
        writeLocalOption: (k, v) async =>
            v.isEmpty ? localOptions.remove(k) : localOptions[k] = v,
        isEmployeeLoggedInProvider: () => false,
        requestOverride: (method, uri, {headers, body}) async {
          paths.add('$method ${uri.path}');
          if (uri.path == '/api/assist/redeem') {
            return KapiAssistHttpResponse(
              200,
              jsonEncode({
                'assist_id': 'assist-blocked',
                'direction': kAssistDirectionEmployeeToGuest,
                'expires_at': '2026-12-29T10:00:00Z',
                'guest_token': 'tok-blocked',
                'client_config': {
                  'id_server': 'uu.kapi.work',
                  'relay_server': 'uu.kapi.work',
                  'key': _testPubKey,
                  'api_server': kKapiBootstrapApiServer,
                },
              }),
            );
          }
          if (uri.path == '/api/assist/leave') {
            expect(headers?['Authorization'], 'Bearer tok-blocked');
            return const KapiAssistHttpResponse(200, '{}');
          }
          return const KapiAssistHttpResponse(404, '{}');
        },
      );

      await expectLater(
        () => svc.redeemCode(
          code: 'KP48-92TX',
          peerId: '328247367',
          uuid: 'u-1',
        ),
        throwsA(isA<KapiAssistException>().having((e) => e.statusCode, 'code', 409)),
      );
      expect(paths, ['POST /api/assist/redeem', 'POST /api/assist/leave']);
      expect(svc.guestSessionNotifier.value, isNull);
      expect(localOptions[kOptionKapiAssistToken], isNull);
      expect(localOptions[kOptionKapiAssistSession], isNull);
      expect(
        (jsonDecode(globalOptionsJson) as Map)['custom-rendezvous-server'],
        'selfhost.example.org',
      );
    });

    test(
        'pollGuestStatus ignores stale 200 after leave and stale 401 after re-redeem',
        () async {
      var globalOptionsJson = '{}';
      final localOptions = <String, String>{};
      final firstPollCompleter = Completer<KapiAssistHttpResponse>();
      var pollCount = 0;

      final svc = KapiAssistService(
        apiBaseUrlProvider: () async => kKapiBootstrapApiServer,
        readOptionsJson: () => globalOptionsJson,
        writeOptionsJson: (j) async => globalOptionsJson = j,
        readLocalOption: (k) => localOptions[k] ?? '',
        writeLocalOption: (k, v) async =>
            v.isEmpty ? localOptions.remove(k) : localOptions[k] = v,
        closeRemoteWindows: () async {},
        isEmployeeLoggedInProvider: () => false,
        nowProvider: () => DateTime.utc(2026, 12, 29, 9, 0, 0),
        requestOverride: (method, uri, {headers, body}) async {
          if (uri.path == '/api/assist/redeem') {
            final decoded = jsonDecode(body ?? '{}') as Map;
            final isSecond = decoded['code'] == 'KP5599ZZ';
            return KapiAssistHttpResponse(
              200,
              jsonEncode({
                'assist_id': isSecond ? 'assist-2' : 'assist-1',
                'direction': kAssistDirectionEmployeeToGuest,
                'expires_at': '2026-12-29T10:00:00Z',
                'guest_token': isSecond ? 'tok-2' : 'tok-1',
                'client_config': {
                  'id_server': 'uu.kapi.work',
                  'relay_server': 'relay.kapi.work',
                  'key': _testPubKey,
                  'api_server': kKapiBootstrapApiServer,
                },
              }),
            );
          }
          if (uri.path == '/api/assist/status') {
            pollCount++;
            if (pollCount == 1) {
              return firstPollCompleter.future;
            }
          }
          return const KapiAssistHttpResponse(200, '{}');
        },
      );

      await svc.redeemCode(code: 'KP48-92TX', peerId: '328247367', uuid: 'u1');
      final inFlight = svc.pollGuestStatus();
      // User leaves while poll #1 is in flight.
      await svc.leaveGuestSession();
      expect(svc.guestSessionNotifier.value, isNull);

      // Late 200 arrives for exited session -> must NOT resurrect banner or metadata.
      firstPollCompleter.complete(KapiAssistHttpResponse(
        200,
        jsonEncode({
          'active': true,
          'assist_id': 'assist-1',
          'expires_at': '2026-12-29T10:00:00Z',
        }),
      ));
      expect(await inFlight, isFalse);
      expect(svc.guestSessionNotifier.value, isNull);
      expect(localOptions[kOptionKapiAssistSession], isNull);

      // Now test stale 401 from an older session after redeeming a newer session.
      final secondPollCompleter = Completer<KapiAssistHttpResponse>();
      var closedCount = 0;
      final svc2 = KapiAssistService(
        apiBaseUrlProvider: () async => kKapiBootstrapApiServer,
        readOptionsJson: () => globalOptionsJson,
        writeOptionsJson: (j) async => globalOptionsJson = j,
        readLocalOption: (k) => localOptions[k] ?? '',
        writeLocalOption: (k, v) async =>
            v.isEmpty ? localOptions.remove(k) : localOptions[k] = v,
        closeRemoteWindows: () async => closedCount++,
        isEmployeeLoggedInProvider: () => false,
        nowProvider: () => DateTime.utc(2026, 12, 29, 9, 0, 0),
        requestOverride: (method, uri, {headers, body}) async {
          if (uri.path == '/api/assist/redeem') {
            final decoded = jsonDecode(body ?? '{}') as Map;
            final isNew = decoded['code'] == 'KP5599ZZ';
            return KapiAssistHttpResponse(
              200,
              jsonEncode({
                'assist_id': isNew ? 'assist-new' : 'assist-old',
                'direction': kAssistDirectionEmployeeToGuest,
                'expires_at': '2026-12-29T10:00:00Z',
                'guest_token': isNew ? 'tok-new' : 'tok-old',
                'client_config': {
                  'id_server': 'uu.kapi.work',
                  'relay_server': 'relay.kapi.work',
                  'key': _testPubKey,
                  'api_server': kKapiBootstrapApiServer,
                },
              }),
            );
          }
          if (uri.path == '/api/assist/status') {
            return secondPollCompleter.future;
          }
          return const KapiAssistHttpResponse(200, '{}');
        },
      );

      await svc2.redeemCode(code: 'KP48-92TX', peerId: '328247367', uuid: 'u1');
      final oldPoll = svc2.pollGuestStatus();
      await svc2.redeemCode(code: 'KP55-99ZZ', peerId: '328247367', uuid: 'u1');
      expect(svc2.guestSessionNotifier.value?.assistId, 'assist-new');

      // Stale 401 for assist-old must NOT tear down assist-new.
      secondPollCompleter.complete(
        const KapiAssistHttpResponse(401, '{"error":"Unauthorized"}'),
      );
      expect(await oldPoll, isTrue);
      expect(closedCount, 0);
      expect(svc2.guestSessionNotifier.value?.assistId, 'assist-new');
      expect(localOptions[kOptionKapiAssistToken], 'tok-new');
      svc.stopGuestStatusPolling();
      svc2.stopGuestStatusPolling();
    });

    test(
        'teardown clears server options (including distinct relay) BEFORE notifying listeners, and loadPersisted cleans orphaned metadata',
        () async {
      var globalOptionsJson = jsonEncode({
        'custom-rendezvous-server': 'uu.kapi.work',
        'relay-server': 'relay.kapi.work',
        'key': _testPubKey,
        'api-server': kKapiBootstrapApiServer,
      });
      final session = const KapiGuestAssistSession(
        assistId: 'assist-order',
        direction: kAssistDirectionEmployeeToGuest,
        expiresAt: '2026-12-29T10:00:00Z',
        provisionedIdServer: 'uu.kapi.work',
        provisionedRelayServer: 'relay.kapi.work',
        provisionedApiServer: kKapiBootstrapApiServer,
      );
      final localOptions = <String, String>{
        kOptionKapiAssistToken: 'tok-order',
        kOptionKapiAssistSession: jsonEncode(session.toJson()),
      };

      String? serverObservedOnNotify;
      final svc = KapiAssistService(
        readOptionsJson: () => globalOptionsJson,
        writeOptionsJson: (j) async => globalOptionsJson = j,
        readLocalOption: (k) => localOptions[k] ?? '',
        writeLocalOption: (k, v) async =>
            v.isEmpty ? localOptions.remove(k) : localOptions[k] = v,
        closeRemoteWindows: () async {},
        isEmployeeLoggedInProvider: () => false,
      );
      svc.guestSessionNotifier.value = session;
      svc.guestSessionNotifier.addListener(() {
        if (svc.guestSessionNotifier.value == null) {
          final map = jsonDecode(globalOptionsJson) as Map;
          serverObservedOnNotify =
              (map['custom-rendezvous-server'] ?? '').toString();
        }
      });

      await svc.teardownGuestSession();
      expect(serverObservedOnNotify, '');
      expect(jsonDecode(globalOptionsJson), isEmpty);

      // Orphaned session metadata (no token) must still clean stranded options on startup.
      globalOptionsJson = jsonEncode({
        'custom-rendezvous-server': 'uu.kapi.work',
        'relay-server': 'relay.kapi.work',
        'key': _testPubKey,
      });
      localOptions[kOptionKapiAssistSession] = jsonEncode(session.toJson());
      localOptions.remove(kOptionKapiAssistToken);

      expect(await svc.loadPersistedGuestSession(), isNull);
      expect(jsonDecode(globalOptionsJson), isEmpty);
      expect(localOptions[kOptionKapiAssistSession], isNull);
    });

    test(
        'clearGuestSessionOnSsoLogin notifies /api/assist/leave, closes remote windows, and preserves company server options',
        () async {
      var globalOptionsJson = jsonEncode({
        'custom-rendezvous-server': 'uu.kapi.work',
        'key': _testPubKey,
        'api-server': kKapiBootstrapApiServer,
      });
      const session = KapiGuestAssistSession(
        assistId: 'assist-sso',
        direction: kAssistDirectionGuestToEmployee,
        targetPeerId: '100001',
        expiresAt: '2026-12-29T10:00:00Z',
        provisionedIdServer: 'uu.kapi.work',
        provisionedApiServer: kKapiBootstrapApiServer,
      );
      final localOptions = <String, String>{
        kOptionKapiAssistToken: 'tok-sso',
        kOptionKapiAssistSession: jsonEncode(session.toJson()),
      };
      var closedWindows = 0;
      var leaveCalled = false;

      final svc = KapiAssistService(
        readOptionsJson: () => globalOptionsJson,
        writeOptionsJson: (j) async => globalOptionsJson = j,
        readLocalOption: (k) => localOptions[k] ?? '',
        writeLocalOption: (k, v) async =>
            v.isEmpty ? localOptions.remove(k) : localOptions[k] = v,
        closeRemoteWindows: () async => closedWindows++,
        isEmployeeLoggedInProvider: () => true,
        requestOverride: (method, uri, {headers, body}) async {
          if (method == 'POST' && uri.path == '/api/assist/leave') {
            expect(headers?['Authorization'], 'Bearer tok-sso');
            leaveCalled = true;
            return const KapiAssistHttpResponse(200, '{}');
          }
          return const KapiAssistHttpResponse(404, '{}');
        },
      );
      svc.guestSessionNotifier.value = session;

      await svc.clearGuestSessionOnSsoLogin();
      expect(leaveCalled, isTrue);
      expect(closedWindows, 1);
      expect(svc.guestSessionNotifier.value, isNull);
      expect(localOptions[kOptionKapiAssistToken], isNull);
      expect(localOptions[kOptionKapiAssistSession], isNull);
      final opts = jsonDecode(globalOptionsJson) as Map;
      expect(opts['custom-rendezvous-server'], 'uu.kapi.work');
      expect(opts['key'], _testPubKey);
    });

    test('createSession strips whitespace from target_peer_id', () async {
      String? sentTargetPeerId;
      final svc = KapiAssistService(
        apiBaseUrlProvider: () async => kKapiBootstrapApiServer,
        employeeHeadersProvider: () => {'Authorization': 'Bearer emp'},
        requestOverride: (method, uri, {headers, body}) async {
          final decoded = jsonDecode(body ?? '{}') as Map;
          sentTargetPeerId = decoded['target_peer_id']?.toString();
          return KapiAssistHttpResponse(
            200,
            jsonEncode({
              'id': 's1',
              'code': 'KP48-92TX',
              'direction': kAssistDirectionGuestToEmployee,
              'status': 'pending',
              'target_peer_id': sentTargetPeerId,
            }),
          );
        },
      );

      await svc.createSession(
        direction: kAssistDirectionGuestToEmployee,
        targetPeerId: '100 001 234',
      );
      expect(sentTargetPeerId, '100001234');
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

    testWidgets(
        'KapiEmployeeExternalAssistCard handles duplicate/unowned devices and empty-list transitions safely',
        (tester) async {
      final svc = KapiAssistService(
        apiBaseUrlProvider: () async => kKapiBootstrapApiServer,
        employeeHeadersProvider: () => {'Authorization': 'Bearer emp-tok'},
        requestOverride: (method, uri, {headers, body}) async =>
            const KapiAssistHttpResponse(200, '[]'),
      );

      final ownedPeer = Peer.fromJson({
        'id': '100 001 234',
        'hostname': 'OwnedMac',
        'platform': 'macOS',
        'owned_by_me': true,
      });
      final unownedPeer = Peer.fromJson({
        'id': '999888777',
        'hostname': 'ColleaguePC',
        'platform': 'Windows',
        'owned_by_me': false,
      });

      final devicesNotifier = ValueNotifier<List<KapiPeerEntry>>([
        KapiPeerEntry(
          peer: ownedPeer,
          sourceTab: PeerTabIndex.ab,
          tag: '本机',
          isSelf: true,
        ),
        // Duplicate peer ID with different formatting should be deduplicated.
        KapiPeerEntry(
          peer: Peer.fromJson({
            'id': '100001234',
            'hostname': 'OwnedMacDup',
            'platform': 'macOS',
            'owned_by_me': true,
          }),
          sourceTab: PeerTabIndex.ab,
          tag: '同账号免密',
          isSelf: false,
        ),
        // Non-owned colleague peer in personal AB should be excluded.
        KapiPeerEntry(
          peer: unownedPeer,
          sourceTab: PeerTabIndex.ab,
          tag: '云端同步',
          isSelf: false,
        ),
      ]);

      await tester.pumpWidget(_wrap(ValueListenableBuilder<List<KapiPeerEntry>>(
        valueListenable: devicesNotifier,
        builder: (_, devices, __) => SingleChildScrollView(
          child: KapiEmployeeExternalAssistCard(
            myDevices: devices,
            myPeerId: devices.isEmpty ? '' : '100 001 234',
            service: svc,
            onConnectGuest: (_) {},
          ),
        ),
      )));
      await tester.pumpAndSettle();

      await tester.tap(
          find.byKey(const Key('kapi_assist_dir_guest_to_employee')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_assist_target_device_dropdown')),
          findsOneWidget);
      expect(find.textContaining('ColleaguePC'), findsNothing);

      // Transition to empty device list must NOT trigger DropdownButton assertion crash.
      devicesNotifier.value = const [];
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_assist_target_device_dropdown')),
          findsOneWidget);
      devicesNotifier.dispose();
    });

    testWidgets(
        'desktop home renders dedicated guest workspace for both guest_to_employee and employee_to_guest',
        (tester) async {
      String? connectedPeer;
      final idCtrl = IDTextEditingController();

      // 1) guest_to_employee: prominent 1-click connect card
      await tester.pumpWidget(_wrap(KapiDesktopHomeContent(
        serverId: '328 247 367',
        password: '',
        showOneTimePassword: false,
        passwordVisible: false,
        isIncomingOnly: false,
        isOutgoingOnly: false,
        disableSettings: false,
        isLoggedIn: false,
        hasConfiguredServer: true,
        guestAssistSession: const KapiGuestAssistSession(
          assistId: 'a-g2e',
          direction: kAssistDirectionGuestToEmployee,
          creatorDisplayName: 'Alice',
          targetPeerId: '100001234',
          targetDeviceName: 'AliceMac',
          expiresAt: '2026-12-29T10:00:00Z',
          provisionedIdServer: 'uu.kapi.work',
          provisionedApiServer: kKapiBootstrapApiServer,
        ),
        serviceStopped: false,
        serviceStatus: SvcStatus.ready,
        systemError: '',
        idController: idCtrl,
        onCopyId: () {},
        onCopyPassword: () {},
        onTogglePasswordVisible: () {},
        onRefreshPassword: () {},
        onOpenSettings: () {},
        onOpenSafetySettings: () {},
        onStartService: () {},
        onConnect: (peerId, _) => connectedPeer = peerId,
      )));

      expect(find.byKey(const Key('kapi_guest_assist_workspace_card')),
          findsOneWidget);
      expect(find.text('暂无会话'), findsNothing);
      await tester.tap(find.byKey(const Key('kapi_guest_workspace_connect_btn')));
      expect(connectedPeer, '100001234');

      // 2) employee_to_guest: waiting status + embedded local host card
      await tester.pumpWidget(_wrap(KapiDesktopHomeContent(
        serverId: '328 247 367',
        password: 'abc123',
        showOneTimePassword: true,
        passwordVisible: true,
        isIncomingOnly: false,
        isOutgoingOnly: false,
        disableSettings: false,
        isLoggedIn: false,
        hasConfiguredServer: true,
        guestAssistSession: const KapiGuestAssistSession(
          assistId: 'a-e2g',
          direction: kAssistDirectionEmployeeToGuest,
          creatorDisplayName: 'Bob',
          expiresAt: '2026-12-29T10:00:00Z',
          provisionedIdServer: 'uu.kapi.work',
          provisionedApiServer: kKapiBootstrapApiServer,
        ),
        serviceStopped: false,
        serviceStatus: SvcStatus.ready,
        systemError: '',
        idController: idCtrl,
        onCopyId: () {},
        onCopyPassword: () {},
        onTogglePasswordVisible: () {},
        onRefreshPassword: () {},
        onOpenSettings: () {},
        onOpenSafetySettings: () {},
        onStartService: () {},
        onConnect: (_, __) {},
      )));

      expect(find.byKey(const Key('kapi_guest_assist_workspace_card')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_guest_workspace_waiting_card')),
          findsOneWidget);
      expect(find.text('328 247 367'), findsOneWidget);
      expect(find.text('暂无会话'), findsNothing);
      idCtrl.dispose();
    });
  });
}
