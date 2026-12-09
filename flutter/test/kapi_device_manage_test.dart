import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/kapi_device_manage_dialogs.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/kapi_device_manage_service.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('KapiDeviceManageService', () {
    test('searches users, lists/creates/revokes shares, and unbinds device',
        () async {
      final calls = <(String, String, String?)>[];
      final service = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://kapidesk-api.kapi.work/',
        headersProvider: () => {'Authorization': 'Bearer tok-1'},
        requestOverride: (method, uri, {headers, body}) async {
          expect(headers?['Authorization'], 'Bearer tok-1');
          calls.add((method, uri.toString(), body));
          if (method == 'GET' && uri.path == '/api/users/search') {
            return KapiDeviceManageHttpResponse(
              200,
              jsonEncode([
                {
                  'username': 'zhangsan',
                  'email': 'zhangsan@example.com',
                  'display_name': '张三',
                },
              ]),
            );
          }
          if (method == 'GET' && uri.path == '/api/shares') {
            return KapiDeviceManageHttpResponse(
              200,
              jsonEncode({
                'outgoing': [
                  {
                    'id': 'sh-1',
                    'peer_id': '360 934 354',
                    'target_username': 'zhangsan',
                    'target_email': 'zhangsan@example.com',
                    'expires_at': '2026-12-10T12:00:00Z',
                  },
                  {
                    'id': 'sh-other',
                    'peer_id': '999999999',
                    'target_username': 'lisi',
                    'target_email': 'lisi@example.com',
                  },
                ],
                'incoming': [],
              }),
            );
          }
          if (method == 'POST' && uri.path == '/api/shares') {
            return KapiDeviceManageHttpResponse(
              200,
              jsonEncode({'id': 'sh-2'}),
            );
          }
          if (method == 'DELETE' && uri.path == '/api/shares/sh-1') {
            return const KapiDeviceManageHttpResponse(200, '{}');
          }
          if (method == 'DELETE' && uri.path == '/api/devices/360934354') {
            return const KapiDeviceManageHttpResponse(200, '{}');
          }
          return const KapiDeviceManageHttpResponse(404, '{"error":"missing"}');
        },
      );

      final users = await service.searchUsers('zhang');
      expect(users.length, 1);
      expect(users.single.displayLabel, '张三 (@zhangsan)');

      final shares = await service.listOutgoingSharesForPeer('360934354');
      expect(shares.length, 1);
      expect(shares.single.id, 'sh-1');

      final newId = await service.createShare(
        peerId: '360 934 354',
        target: 'zhangsan',
        expiryHours: 24,
      );
      expect(newId, 'sh-2');
      final createBody = jsonDecode(calls.last.$3!) as Map<String, dynamic>;
      expect(createBody['peer_id'], '360934354');
      expect(createBody['target'], 'zhangsan');
      expect(createBody['expiry_hours'], 24);

      await service.revokeShare('sh-1');
      await service.unbindDevice('360 934 354');
      expect(calls.last.$1, 'DELETE');
      expect(calls.last.$2, 'https://kapidesk-api.kapi.work/api/devices/360934354');
    });

    test('flags 404 as unsupported server for console fallback', () async {
      final service = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://kapidesk-api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (_, __, {headers, body}) async =>
            const KapiDeviceManageHttpResponse(404, '404 page not found'),
      );
      await expectLater(
        service.listOutgoingSharesForPeer('360934354'),
        throwsA(isA<KapiDeviceManageException>()
            .having((e) => e.isUnsupportedServer, 'isUnsupportedServer', true)),
      );
    });
  });

  group('KapiShareDeviceDialog & UnbindDialog', () {
    testWidgets('searches colleague, creates share, and revokes share',
        (tester) async {
      final outgoing = <Map<String, dynamic>>[];
      final service = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://kapidesk-api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (method, uri, {headers, body}) async {
          if (method == 'GET' && uri.path == '/api/shares') {
            return KapiDeviceManageHttpResponse(
              200,
              jsonEncode({'outgoing': outgoing, 'incoming': []}),
            );
          }
          if (method == 'GET' && uri.path == '/api/users/search') {
            return KapiDeviceManageHttpResponse(
              200,
              jsonEncode([
                {
                  'username': 'bob',
                  'email': 'bob@example.com',
                  'display_name': 'Bob',
                },
              ]),
            );
          }
          if (method == 'POST' && uri.path == '/api/shares') {
            final req = jsonDecode(body!) as Map<String, dynamic>;
            outgoing.add({
              'id': 'sh-new',
              'peer_id': req['peer_id'],
              'target_username': req['target'],
              'target_email': 'bob@example.com',
              'expires_at': '',
            });
            return KapiDeviceManageHttpResponse(
              200,
              jsonEncode({'id': 'sh-new'}),
            );
          }
          if (method == 'DELETE' && uri.path == '/api/shares/sh-new') {
            outgoing.clear();
            return const KapiDeviceManageHttpResponse(200, '{}');
          }
          return const KapiDeviceManageHttpResponse(404, '{}');
        },
      );

      final peer = Peer.fromJson({
        'id': '360934354',
        'hostname': 'Studio-Mac',
        'owned_by_me': true,
      });

      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showKapiShareDeviceDialog(
                context,
                peer: peer,
                isZh: true,
                service: service,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_share_device_dialog')), findsOneWidget);
      await tester.enterText(
          find.byKey(const Key('kapi_share_target_input')), 'bob');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      expect(
          find.byKey(const Key('kapi_share_user_option_bob')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_share_user_option_bob')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('kapi_share_submit_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_share_revoke_sh-new')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_share_revoke_sh-new')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_share_revoke_sh-new')), findsNothing);
    });

    testWidgets('unbind confirmation calls unbindDevice and onUnbound',
        (tester) async {
      var unboundApiCalled = false;
      var onUnboundCalled = false;
      final service = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://kapidesk-api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (method, uri, {headers, body}) async {
          if (method == 'DELETE' && uri.path == '/api/devices/360934354') {
            unboundApiCalled = true;
            return const KapiDeviceManageHttpResponse(200, '{}');
          }
          return const KapiDeviceManageHttpResponse(404, '{}');
        },
      );
      final peer = Peer.fromJson({
        'id': '360934354',
        'hostname': 'Studio-Mac',
        'owned_by_me': true,
      });

      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showKapiUnbindDeviceDialog(
                context,
                peer: peer,
                isSelf: true,
                isZh: true,
                service: service,
                onUnbound: () async => onUnboundCalled = true,
              ),
              child: const Text('unbind'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('unbind'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('kapi_unbind_confirm_btn')));
      await tester.pumpAndSettle();
      expect(unboundApiCalled, isTrue);
      expect(onUnboundCalled, isTrue);
    });
  });

  group('Shared passwordless badge & owned menu items', () {
    testWidgets('mobile shared passwordless card displays 免密 badge',
        (tester) async {
      final sharedPeer = Peer.fromJson({
        'id': '888777666',
        'hostname': 'Colleague-Mac',
        'owned_by_me': false,
        'passwordless_scope': 'shared',
      });
      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: const [],
        recentPeers: const [],
        sharedPeers: [
          MobileSharedPeerInput(peer: sharedPeer, ownerLabel: 'alice'),
        ],
      );

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: MobileHomeSectionsList(
            sections: sections,
            forceZh: true,
            onTapPeer: (_) {},
            onToggleFavorite: (_) {},
            platformIconBuilder: (_) => const Icon(Icons.laptop_mac),
          ),
        ),
      ));

      expect(find.byKey(const Key('mobile_peer_passwordless_badge_888777666')),
          findsOneWidget);
      expect(find.byKey(const Key('mobile_peer_shared_badge_888777666')),
          findsOneWidget);
    });

    test('mobile menu exposes share and unbind only when owned', () {
      final entry = MobileHomePeerEntry(
        peer: Peer.fromJson({'id': '123', 'owned_by_me': true}),
        isFavorite: false,
        isLan: false,
        online: true,
        sourceTab: PeerTabIndex.ab,
        isSyncedPersonal: true,
      );
      final ownedSpecs = buildMobilePeerMenuSpecs(
        entry: entry,
        isZh: true,
        canAddToMyDevices: false,
        hasSavedPassword: false,
        canShare: true,
        canUnbind: true,
      );
      expect(ownedSpecs.map((s) => s.action), contains(MobilePeerMenuAction.shareDevice));
      expect(ownedSpecs.map((s) => s.action), contains(MobilePeerMenuAction.unbindDevice));

      final otherSpecs = buildMobilePeerMenuSpecs(
        entry: entry,
        isZh: true,
        canAddToMyDevices: false,
        hasSavedPassword: false,
      );
      expect(otherSpecs.map((s) => s.action), isNot(contains(MobilePeerMenuAction.shareDevice)));
      expect(otherSpecs.map((s) => s.action), isNot(contains(MobilePeerMenuAction.unbindDevice)));
    });

    testWidgets('desktop peer card menu shows share and unbind when enabled',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      addTearDown(() => kapiTranslateOverride = null);
      final actions = <KapiPeerCardAction>[];
      final entry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '360934354',
          'hostname': 'My-Mac',
          'owned_by_me': true,
        }),
        sourceTab: PeerTabIndex.ab,
        tag: '同账号免密',
        online: true,
        canShare: true,
        canUnbind: true,
        canRename: true,
        canRemove: true,
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 680,
            height: 360,
            child: KapiDesktopPeersPanelContent(
              tabs: const [KapiPeerTabKind.myDevices],
              activeTab: KapiPeerTabKind.myDevices,
              entries: [entry],
              onSelectTab: (_) {},
              onToggleSearch: () {},
              onSearchChanged: (_) {},
              onToggleViewMode: () {},
              onConnect: (_) {},
              onAction: (_, action) => actions.add(action),
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(const Key('kapi_peer_menu_360934354')));
      await tester.pumpAndSettle();
      expect(find.text('共享给同事'), findsOneWidget);
      expect(find.text('解绑设备'), findsOneWidget);

      await tester.tap(find.text('共享给同事'));
      await tester.pumpAndSettle();
      expect(actions, [KapiPeerCardAction.shareDevice]);
    });

    test(
        'distinguishes structured 404 API errors from unsupported older servers and validates API URLs',
        () async {
      // Valid & invalid base URLs.
      expect(
        tryParseKapiApiBaseUri('HTTPS://API.KAPI.WORK///')?.toString(),
        'https://api.kapi.work',
      );
      expect(tryParseKapiApiBaseUri('https://'), isNull);
      expect(tryParseKapiApiBaseUri('file:///etc/passwd'), isNull);
      expect(tryParseKapiApiBaseUri('https://user:pass@api.kapi.work'), isNull);
      expect(tryParseKapiApiBaseUri('https://api.kapi.work?a=1'), isNull);
      expect(tryParseKapiApiBaseUri('https://api.kapi.work#frag'), isNull);

      // Invalid base URL falls back safely to default console URI.
      final badUrlSvc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'file:///etc/passwd',
        headersProvider: () => {'Authorization': 'Bearer tok'},
      );
      expect(
        (await badUrlSvc.buildConsoleUri()).toString(),
        'https://kapidesk-api.kapi.work/console',
      );
      await expectLater(
        badUrlSvc.unbindDevice('123456789'),
        throwsA(isA<KapiDeviceManageException>()
            .having((e) => e.statusCode, 'statusCode', 0)),
      );

      // Empty IDs fail fast instead of silently succeeding.
      final okSvc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
      );
      await expectLater(
        okSvc.unbindDevice('   '),
        throwsA(isA<KapiDeviceManageException>()
            .having((e) => e.statusCode, 'statusCode', 400)),
      );
      await expectLater(
        okSvc.revokeShare(''),
        throwsA(isA<KapiDeviceManageException>()
            .having((e) => e.statusCode, 'statusCode', 400)),
      );

      // Empty Bearer fails fast with 401.
      final emptyAuthSvc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer '},
      );
      await expectLater(
        emptyAuthSvc.listOutgoingSharesForPeer('123'),
        throwsA(isA<KapiDeviceManageException>()
            .having((e) => e.statusCode, 'statusCode', 401)),
      );

      // Application-level JSON 404 {"error":"Not found"} is NOT unsupportedServer.
      final app404Svc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (_, __, {headers, body}) async =>
            const KapiDeviceManageHttpResponse(404, '{"error":"Not found"}'),
      );
      await expectLater(
        app404Svc.unbindDevice('123456789'),
        throwsA(isA<KapiDeviceManageException>()
            .having((e) => e.isUnsupportedServer, 'isUnsupportedServer', false)
            .having((e) => e.message, 'message', 'Not found')),
      );

      // Route-level plain-text 404 from older server IS unsupportedServer (no raw HTML/text leak).
      final route404Svc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (_, __, {headers, body}) async =>
            const KapiDeviceManageHttpResponse(404, '404 page not found\n'),
      );
      await expectLater(
        route404Svc.unbindDevice('123456789'),
        throwsA(isA<KapiDeviceManageException>()
            .having((e) => e.isUnsupportedServer, 'isUnsupportedServer', true)
            .having((e) => e.message, 'message', 'HTTP 404')),
      );

      // Handles null outgoing, null search, and RFC3339Nano expires_at cleanly.
      final nullishSvc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (method, uri, {headers, body}) async {
          if (uri.path == '/api/users/search') {
            return const KapiDeviceManageHttpResponse(200, 'null');
          }
          return const KapiDeviceManageHttpResponse(200, '{"outgoing":null}');
        },
      );
      expect(await nullishSvc.searchUsers('bob'), isEmpty);
      expect(await nullishSvc.listOutgoingSharesForPeer('123'), isEmpty);
    });

    testWidgets(
        'KapiShareDeviceDialog handles 404 console fallback, stale search races, and RFC3339Nano expiry',
        (tester) async {
      // 1. Plain-text 404 shows Console fallback button and catches launch errors cleanly.
      Uri? launchedUri;
      final fallbackSvc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://desk.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (_, __, {headers, body}) async =>
            const KapiDeviceManageHttpResponse(404, '404 page not found\n'),
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: KapiShareDeviceDialog(
            peer: Peer.fromJson({'id': '360934354', 'hostname': 'My-Mac'}),
            isZh: true,
            service: fallbackSvc,
            launchConsoleOverride: (uri) async {
              launchedUri = uri;
              throw Exception('browser unavailable');
            },
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_share_open_console_btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_share_open_console_btn')));
      await tester.pumpAndSettle();
      expect(launchedUri?.toString(), 'https://desk.kapi.work/console');
      expect(find.byKey(const Key('kapi_share_error_text')), findsOneWidget);

      // 2. Stale search failure must not wipe newer search results; selecting suggestion cancels pending search.
      final aliceCompleter = Completer<KapiDeviceManageHttpResponse>();
      final bobCompleter = Completer<KapiDeviceManageHttpResponse>();
      final raceSvc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://desk.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (method, uri, {headers, body}) async {
          if (uri.path == '/api/shares') {
            return KapiDeviceManageHttpResponse(
              200,
              jsonEncode({
                'outgoing': [
                  {
                    'id': 's-nano',
                    'peer_id': '360934354',
                    'target_username': 'charlie',
                    'target_email': 'charlie@example.com',
                    'expires_at': '2026-12-10T08:30:00.123456789Z',
                  }
                ],
              }),
            );
          }
          final q = uri.queryParameters['q'];
          if (q == 'alice') return aliceCompleter.future;
          return bobCompleter.future;
        },
      );

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: KapiShareDeviceDialog(
            key: const ValueKey('race_dialog'),
            peer: Peer.fromJson({'id': '360934354', 'hostname': 'My-Mac'}),
            isZh: true,
            service: raceSvc,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('2026-12-10 16:30'), findsOneWidget);

      await tester.enterText(
          find.byKey(const Key('kapi_share_target_input')), 'alice');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.enterText(
          find.byKey(const Key('kapi_share_target_input')), 'bob');
      await tester.pump(const Duration(milliseconds: 250));

      // Bob resolves first with a suggestion.
      bobCompleter.complete(KapiDeviceManageHttpResponse(
        200,
        jsonEncode([
          {'username': 'bob', 'email': 'bob@example.com', 'display_name': 'Bob'}
        ]),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_share_user_option_bob')), findsOneWidget);

      // Stale Alice search fails afterwards -> Bob suggestion must remain visible!
      aliceCompleter.completeError(Exception('network timeout'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_share_user_option_bob')), findsOneWidget);

      // Tapping Bob clears suggestions and places cursor at end.
      await tester.tap(find.byKey(const Key('kapi_share_user_option_bob')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_share_user_option_bob')), findsNothing);
    });

    testWidgets(
        'showKapiUnbindDeviceDialog keeps success when onUnbound fails and does not misclassify structured 404',
        (tester) async {
      // 1. Structured 404 shows inline error, NOT unsupported console fallback.
      final app404Svc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://desk.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (_, __, {headers, body}) async =>
            const KapiDeviceManageHttpResponse(404, '{"error":"Not found"}'),
      );
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (ctx) => TextButton(
            onPressed: () {
              showKapiUnbindDeviceDialog(
                ctx,
                peer: Peer.fromJson({'id': '360934354', 'hostname': 'My-Mac'}),
                isSelf: false,
                isZh: true,
                service: app404Svc,
              );
            },
            child: const Text('Open404'),
          ),
        ),
      ));
      await tester.tap(find.text('Open404'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kapi_unbind_confirm_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_unbind_open_console_btn')), findsNothing);
      expect(find.text('Not found'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 2. Post-unbind refresh exception still closes dialog returning true.
      bool? dialogResult;
      final okSvc = KapiDeviceManageService(
        apiBaseUrlProvider: () async => 'https://desk.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (_, __, {headers, body}) async =>
            const KapiDeviceManageHttpResponse(200, '{}'),
      );
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (ctx) => TextButton(
            onPressed: () async {
              dialogResult = await showKapiUnbindDeviceDialog(
                ctx,
                peer: Peer.fromJson({'id': '360934354', 'hostname': 'My-Mac'}),
                isSelf: false,
                isZh: true,
                service: okSvc,
                onUnbound: () async => throw Exception('refresh offline'),
              );
            },
            child: const Text('OpenOk'),
          ),
        ),
      ));
      await tester.tap(find.text('OpenOk'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kapi_unbind_confirm_btn')));
      await tester.pumpAndSettle();
      expect(dialogResult, isTrue);
    });

    testWidgets(
        'non-passwordless shared peer hides 免密 badge and narrow desktop card does not overflow long shared tag',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      addTearDown(() => kapiTranslateOverride = null);

      final plainShared = Peer.fromJson({
        'id': '999000111',
        'hostname': 'Legacy-Shared',
        'owned_by_me': false,
        'passwordless_scope': '',
      });
      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: const [],
        recentPeers: const [],
        sharedPeers: [
          MobileSharedPeerInput(peer: plainShared, ownerLabel: 'alice'),
        ],
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: MobileHomeSectionsList(
            sections: sections,
            forceZh: true,
            onTapPeer: (_) {},
            onToggleFavorite: (_) {},
            platformIconBuilder: (_) => const Icon(Icons.laptop_mac),
          ),
        ),
      ));
      expect(find.byKey(const Key('mobile_peer_passwordless_badge_999000111')),
          findsNothing);

      // Desktop 2-column narrow width (480px) with long shared passwordless tag -> zero RenderFlex overflow.
      final longSharedEntry = KapiPeerEntry(
        peer: Peer.fromJson({
          'id': '888777666',
          'hostname': 'VeryLongColleagueWorkstationHostname',
          'owned_by_me': false,
          'passwordless_scope': 'shared',
        }),
        sourceTab: PeerTabIndex.ab,
        tag: '来自 张三 (zhangsan) 的共享 · 免密',
        online: true,
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 480,
            height: 260,
            child: KapiDesktopPeersPanelContent(
              tabs: const [KapiPeerTabKind.shared],
              activeTab: KapiPeerTabKind.shared,
              entries: [longSharedEntry],
              isGridView: true,
              onSelectTab: (_) {},
              onToggleSearch: () {},
              onSearchChanged: (_) {},
              onToggleViewMode: () {},
              onConnect: (_) {},
              onAction: (_, __) {},
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('来自 张三 (zhangsan) 的共享 · 免密'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
