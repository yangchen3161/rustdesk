import 'dart:convert';

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show isTest;
import 'package:flutter_hbb/common/widgets/kapi_takeover_ui.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/mobile_network_readiness.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';
import 'package:flutter_hbb/models/kapi_device_manage_service.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeFFI extends Fake implements FFI {}

class _CmTestBinding extends Fake implements RustdeskImpl {
  @override
  String translate({required String name, required String locale, dynamic hint}) =>
      name;
}

void main() {
  setUp(() {
    kapiTranslateOverride = (key) => key;
  });

  tearDown(() {
    kapiTranslateOverride = null;
  });

  group('KapiActiveSessionInfo', () {
    final futureExp =
        DateTime.now().toUtc().add(const Duration(minutes: 5)).toIso8601String();
    final pastExp = DateTime.now()
        .toUtc()
        .subtract(const Duration(seconds: 5))
        .toIso8601String();

    test('parses valid active session and drops expired sessions', () {
      final valid = KapiActiveSessionInfo.tryParse({
        'is_self_account': true,
        'is_owner_controlled': true,
        'actor_username': 'alice',
        'actor_name': 'Alice',
        'controller_peer_id': ' 999 888 777 ',
        'controller_name': 'MacBook Pro',
        'controller_platform': 'macOS',
        'privacy_active': true,
        'expires_at': futureExp,
      });
      expect(valid, isNotNull);
      expect(valid!.isSelfAccount, isTrue);
      expect(valid.controllerPeerId, '999888777');
      expect(valid.isControlledByLocalPeer('999 888 777'), isTrue);
      expect(valid.isControlledByLocalPeer('111222333'), isFalse);
      expect(
        valid.cardBadgeLabel(isZh: true, myPeerId: '111222333'),
        'MacBook Pro 控制中 · 接管',
      );
      expect(
        valid.cardBadgeLabel(isZh: true, myPeerId: '999888777'),
        '本机控制中',
      );

      final expired = KapiActiveSessionInfo.tryParse({
        'is_self_account': true,
        'expires_at': pastExp,
      });
      expect(expired, isNull);
    });

    test('formats colleague and legacy badges cleanly', () {
      const colleague = KapiActiveSessionInfo(
        isSelfAccount: false,
        isOwnerControlled: false,
        actorUsername: 'bob',
        actorName: '张三',
      );
      expect(colleague.cardBadgeLabel(isZh: true, myPeerId: '123'), '张三 控制中');
      expect(
        colleague.cardBadgeLabel(isZh: false, myPeerId: '123'),
        '张三 controlling',
      );

      const ownerSession = KapiActiveSessionInfo(
        isSelfAccount: false,
        isOwnerControlled: true,
      );
      expect(
        ownerSession.cardBadgeLabel(isZh: true, myPeerId: '123'),
        '机主 控制中',
      );
    });
  });

  group('KapiActiveSessionStore', () {
    final futureExp =
        DateTime.now().toUtc().add(const Duration(minutes: 5)).toIso8601String();

    test('refreshes from /api/active-sessions, merges inline JSON, and clears on 401',
        () async {
      var calls = 0;
      var statusToReturn = 200;
      String bodyToReturn = jsonEncode({
        'sessions': {
          '123456789': {
            'is_self_account': true,
            'is_owner_controlled': true,
            'controller_peer_id': '987654321',
            'controller_name': 'Alice iPhone',
            'controller_platform': 'iOS',
            'expires_at': futureExp,
          },
        },
      });

      final store = KapiActiveSessionStore(
        apiBaseUrlProvider: () async => 'https://kapidesk-api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer test-token'},
        requestOverride: (uri, {headers}) async {
          calls++;
          expect(uri.path, '/api/active-sessions');
          return KapiDeviceManageHttpResponse(statusToReturn, bodyToReturn);
        },
      );

      await store.refresh();
      expect(calls, 1);
      final s = store.sessionFor('123 456 789');
      expect(s, isNotNull);
      expect(s!.controllerName, 'Alice iPhone');

      // Inline merge from /api/ab/peers
      store.mergeFromPeerJson('222333444', {
        'id': '222333444',
        'active_session': {
          'is_self_account': false,
          'actor_name': '李四',
          'expires_at': futureExp,
        },
      });
      expect(store.sessionFor('222333444')?.actorName, '李四');

      // 401 clears sessions
      statusToReturn = 401;
      bodyToReturn = '{"error":"Unauthorized"}';
      await store.refresh();
      expect(store.sessions, isEmpty);
    });

    test('circuit-breaks cleanly on plain 404 from older servers', () async {
      var calls = 0;
      final store = KapiActiveSessionStore(
        apiBaseUrlProvider: () async => 'https://kapidesk-api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer test-token'},
        requestOverride: (uri, {headers}) async {
          calls++;
          return const KapiDeviceManageHttpResponse(404, '404 page not found');
        },
      );

      await store.refresh();
      await store.refresh();
      expect(calls, 1);

      // clear() resets circuit breaker for next server/session
      store.clear();
      await store.refresh();
      expect(calls, 2);
    });

    test('refresh(force: true) runs while backgrounded and batch merge notifies once',
        () async {
      var calls = 0;
      var notifyCount = 0;
      final store = KapiActiveSessionStore(
        apiBaseUrlProvider: () async => 'https://kapidesk-api.kapi.work',
        headersProvider: () => {'Authorization': 'Bearer test-token'},
        requestOverride: (uri, {headers}) async {
          calls++;
          return KapiDeviceManageHttpResponse(
            200,
            jsonEncode({
              'sessions': {
                '123456789': {
                  'is_self_account': true,
                  'is_owner_controlled': true,
                  'controller_peer_id': '987654321',
                  'controller_name': 'Alice Mac',
                  'controller_platform': 'macOS',
                  'expires_at': futureExp,
                },
              },
            }),
          );
        },
      );
      store.addListener(() => notifyCount++);

      store.setBackgrounded(true);
      await store.refresh();
      expect(calls, 0);

      await store.refresh(force: true);
      expect(calls, 1);
      expect(store.sessionFor('123456789')?.controllerName, 'Alice Mac');

      notifyCount = 0;
      store.mergeFromPeerJsonBatch([
        MapEntry('111222333', {
          'active_session': {
            'is_self_account': false,
            'actor_name': '王五',
            'expires_at': futureExp,
          },
        }),
        MapEntry('444555666', {
          'active_session': {
            'is_self_account': true,
            'controller_name': 'iPad',
            'expires_at': futureExp,
          },
        }),
      ]);
      expect(notifyCount, 1);
      expect(store.sessionFor('111222333')?.actorName, '王五');
      expect(store.sessionFor('444555666')?.controllerName, 'iPad');

      store.setBackgrounded(false);
      store.acquirePolling();
      await Future<void>.delayed(Duration.zero);
      store.releasePolling();
      expect(calls, greaterThanOrEqualTo(2));
    });
  });

  group('Takeover wire parsers & anti-reconnect gate', () {
    test('parses taken-over, owner-confirm, and occupied-by-other payloads', () {
      final taken = KapiTakenOverInfo.parse(
        '$kKapiTakenOverPrefix{"by_name":"MacBook Pro","by_platform":"macOS","by_owner":false}',
      );
      expect(taken.byName, 'MacBook Pro');
      expect(taken.byOwner, isFalse);
      expect(taken.sameAccount, isTrue);
      expect(taken.message(isZh: true), '当前远控已被你的 MacBook Pro 接管');

      final takenByOtherDevice = KapiTakenOverInfo.parse(
        '$kKapiTakenOverPrefix{"by_name":"Win-PC","by_platform":"Windows","by_owner":false,"same_account":false}',
      );
      expect(takenByOtherDevice.sameAccount, isFalse);
      expect(takenByOtherDevice.message(isZh: true), '当前远控已被 Win-PC 接管');

      final byOwner = KapiTakenOverInfo.parse(
        '{"by_name":"Owner Mac","by_platform":"macOS","by_owner":true,"same_account":false}',
      );
      expect(byOwner.message(isZh: true), '设备所有者已接管当前远控');

      final confirm = KapiOccupiedOwnerConfirmInfo.parse(
        '$kKapiOccupiedOwnerConfirmPrefix{"actor_name":"张三","privacy_active":true,"is_legacy":false}',
      );
      expect(confirm.message(isZh: true), contains('张三'));
      expect(confirm.message(isZh: true), contains('隐私远控'));

      final sameAccountConfirm = KapiOccupiedOwnerConfirmInfo.parse(
        '$kKapiOccupiedOwnerConfirmPrefix{"controller_name":"iPhone 16","controller_platform":"iOS","privacy_active":false,"is_legacy":false,"same_account":true,"session_count":1}',
      );
      expect(sameAccountConfirm.sameAccount, isTrue);
      expect(sameAccountConfirm.sessionCount, 1);
      expect(sameAccountConfirm.message(isZh: true), contains('你的 iPhone 16'));

      final multiConfirm = KapiOccupiedOwnerConfirmInfo.parse(
        '$kKapiOccupiedOwnerConfirmPrefix{"controller_name":"iPhone 16","privacy_active":true,"same_account":true,"session_count":2}',
      );
      expect(multiConfirm.sessionCount, 2);
      expect(multiConfirm.message(isZh: true), contains('2 台设备'));
      expect(multiConfirm.message(isZh: true), contains('隐私远控'));

      final legacyConfirm = KapiOccupiedOwnerConfirmInfo.parse(
        '{"controller_name":"Win-PC","is_legacy":true}',
      );
      expect(legacyConfirm.message(isZh: true), contains('Win-PC'));

      final other = KapiOccupiedByOtherInfo.parse(
        '$kKapiOccupiedByOtherPrefix{"actor_name":"李四","is_owner_controlled":false}',
      );
      expect(other.message(isZh: true), contains('李四'));

      final peerJoinedSelf = KapiPeerJoinedInfo.parse(
        '$kKapiPeerJoinedPrefix{"by_name":"iPhone 16","by_platform":"iOS","same_account":true,"view_only":false,"active_count":2}',
      );
      expect(peerJoinedSelf.sameAccount, isTrue);
      expect(peerJoinedSelf.viewOnly, isFalse);
      expect(peerJoinedSelf.activeCount, 2);
      expect(peerJoinedSelf.message(isZh: true), '你的 iPhone 16 已同时接入控制');

      final peerJoinedViewOnly = KapiPeerJoinedInfo.parse(
        '$kKapiPeerJoinedPrefix{"by_name":"MacBook Air","by_platform":"macOS","by_actor_name":"张三","by_owner":false,"same_account":false,"view_only":true,"active_count":3}',
      );
      expect(peerJoinedViewOnly.viewOnly, isTrue);
      expect(peerJoinedViewOnly.activeCount, 3);
      expect(
        peerJoinedViewOnly.message(isZh: true),
        '张三（MacBook Air）已以仅观看模式接入当前设备',
      );
      expect(
        const KapiPeerJoinedInfo(
          byName: '',
          byPlatform: '',
          sameAccount: true,
          viewOnly: false,
        ).message(isZh: false),
        'Another of your devices joined to co-control',
      );

      // canShowKapiMultiSessionChooser hides chooser when local device already holds
      // a live session alongside another device, or when a shared colleague lacks
      // permission to displace/join another user's session.
      final otherSelfSession = const KapiActiveSessionInfo(
        isSelfAccount: true,
        isOwnerControlled: true,
        controllerPeerId: '888888',
        controllerName: 'iPhone',
      );
      final localSelfSession = const KapiActiveSessionInfo(
        isSelfAccount: true,
        isOwnerControlled: true,
        controllerPeerId: '777777',
        controllerName: 'My Mac',
      );
      final ownerSession = const KapiActiveSessionInfo(
        isSelfAccount: false,
        isOwnerControlled: true,
        controllerPeerId: '999999',
        controllerName: 'Owner Mac',
      );
      expect(
        canShowKapiMultiSessionChooser(
          activeSessions: [otherSelfSession],
          myPeerId: '777777',
          isSharedPeer: false,
          ownedByMe: true,
        ),
        isTrue,
      );
      expect(
        canShowKapiMultiSessionChooser(
          activeSessions: [localSelfSession, otherSelfSession],
          myPeerId: '777777',
          isSharedPeer: false,
          ownedByMe: true,
        ),
        isFalse,
      );
      expect(
        canShowKapiMultiSessionChooser(
          activeSessions: [ownerSession],
          myPeerId: '777777',
          isSharedPeer: true,
          ownedByMe: false,
        ),
        isFalse,
      );
      // Mixed [self, owner] on a non-owned shared device also rejects on server: hide chooser.
      expect(
        canShowKapiMultiSessionChooser(
          activeSessions: [otherSelfSession, ownerSession],
          myPeerId: '777777',
          isSharedPeer: true,
          ownedByMe: false,
        ),
        isFalse,
      );
      expect(
        canShowKapiMultiSessionChooser(
          activeSessions: [ownerSession],
          myPeerId: '777777',
          isSharedPeer: true,
          ownedByMe: true,
        ),
        isTrue,
      );

      final peerJoinedOwner = KapiPeerJoinedInfo.parse(
        '$kKapiPeerJoinedPrefix{"by_name":"Owner Mac","by_owner":true,"same_account":false,"view_only":false,"active_count":2}',
      );
      expect(peerJoinedOwner.message(isZh: true), '设备所有者（Owner Mac）已同时接入控制');
    });

    test('isNonRetryableResumeError blocks silent resume on all takeover events',
        () {
      expect(
        isNonRetryableResumeError(
          type: 'kapi-taken-over',
          title: 'Connection Error',
          text: '{"by_name":"iPhone"}',
        ),
        isTrue,
      );
      expect(
        isNonRetryableResumeError(
          type: 'kapi-owner-takeover-confirm',
          title: 'Prompt',
          text: '{}',
        ),
        isTrue,
      );
      expect(
        isNonRetryableResumeError(
          type: 'kapi-occupied-by-other',
          title: 'Connection Error',
          text: '{}',
        ),
        isTrue,
      );
      expect(
        isNonRetryableResumeError(
          type: 'error',
          title: 'Connection Error',
          text: '$kKapiTakenOverPrefix{"by_name":"iPhone"}',
        ),
        isTrue,
      );
    });
  });

  group('Home peer cards render active session badges and takeover CTAs', () {
    final futureExp =
        DateTime.now().toUtc().add(const Duration(minutes: 5)).toIso8601String();

    testWidgets('Desktop card shows badge and switches button to 一键接管 / 切回画面',
        (tester) async {
      final p1 = Peer.fromJson({
        'id': '100001',
        'hostname': 'Office Mac',
        'platform': 'macOS',
        'online': true,
      });
      final p2 = Peer.fromJson({
        'id': '100002',
        'hostname': 'Lab Win',
        'platform': 'Windows',
        'online': true,
      });

      final sessions = <String, KapiActiveSessionInfo>{
        '100001': KapiActiveSessionInfo(
          isSelfAccount: true,
          isOwnerControlled: true,
          controllerPeerId: '888888',
          controllerName: 'iPhone 16',
          controllerPlatform: 'iOS',
          expiresAt: futureExp,
        ),
        '100002': KapiActiveSessionInfo(
          isSelfAccount: true,
          isOwnerControlled: true,
          controllerPeerId: '777777',
          controllerName: 'My Mac',
          controllerPlatform: 'macOS',
          expiresAt: futureExp,
        ),
      };

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1100,
              height: 700,
              child: KapiDesktopPeersPanelContent(
                tabs: const [KapiPeerTabKind.myDevices],
                activeTab: KapiPeerTabKind.myDevices,
                entries: [
                  KapiPeerEntry(
                    peer: p1,
                    sourceTab: PeerTabIndex.ab,
                    tag: '',
                    online: true,
                  ),
                  KapiPeerEntry(
                    peer: p2,
                    sourceTab: PeerTabIndex.ab,
                    tag: '',
                    online: true,
                  ),
                ],
                myPeerId: '777777',
                activeSessionLookup: (id) => sessions[id],
                onSelectTab: (_) {},
                onToggleSearch: () {},
                onSearchChanged: (_) {},
                onToggleViewMode: () {},
                onConnect: (_) {},
                onAction: (_, __) {},
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('kapi_peer_active_badge_100001')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_peer_active_badge_100002')),
          findsOneWidget);
      expect(find.textContaining('iPhone 16'), findsOneWidget);
    });

    testWidgets('Mobile compact card shows active takeover badge and taps cleanly to take over',
        (tester) async {
      final p1 = Peer.fromJson({
        'id': '200001',
        'hostname': 'Studio Mac',
        'platform': 'macOS',
        'online': true,
        'owned_by_me': true,
      });

      final sessions = <String, KapiActiveSessionInfo>{
        '200001': KapiActiveSessionInfo(
          isSelfAccount: true,
          isOwnerControlled: true,
          controllerPeerId: '999999',
          controllerName: 'MacBook Pro',
          controllerPlatform: 'macOS',
          expiresAt: futureExp,
        ),
      };

      MobileHomePeerEntry? tapped;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MobileHomeSectionsList(
              forceZh: true,
              isSignedIn: true,
              sections: MobileHomeSections(
                favorites: const [],
                lanDiscovered: const [],
                recent: const [],
                syncedPersonal: [
                  MobileHomePeerEntry(
                    peer: p1,
                    isFavorite: false,
                    isLan: false,
                    online: true,
                    sourceTab: PeerTabIndex.ab,
                    isSyncedPersonal: true,
                  ),
                ],
              ),
              myPeerId: '555555',
              activeSessionLookup: (id) => sessions[id],
              onTapPeer: (entry) => tapped = entry,
              onToggleFavorite: (_) {},
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('mobile_peer_active_badge_200001')),
          findsOneWidget);
      expect(find.text('MacBook Pro 控制中 · 接管'), findsOneWidget);
      await tester.tap(find.byKey(const Key('mobile_peer_card_200001')));
      expect(tapped?.peer.id, '200001');
    });

    test('KapiActiveSessionStore parses multi-session lists and sends remote disconnect requests',
        () async {
      final posted = <Map<String, dynamic>>[];
      final store = KapiActiveSessionStore(
        apiBaseUrlProvider: () async => 'https://api.kapi.test',
        headersProvider: () => {'Authorization': 'Bearer tok'},
        requestOverride: (uri, {headers}) async => KapiDeviceManageHttpResponse(
          200,
          jsonEncode({
            'sessions_by_peer': {
              '20108820': [
                {
                  'conn_id': 'b-1',
                  'is_self_account': true,
                  'is_owner_controlled': true,
                  'controller_name': 'MacBook Pro',
                  'controller_platform': 'macOS',
                  'privacy_active': true,
                  'view_only': false,
                  'expires_at': futureExp,
                },
                {
                  'conn_id': 'b-2',
                  'is_self_account': true,
                  'is_owner_controlled': true,
                  'controller_name': 'iPhone 16',
                  'controller_platform': 'iOS',
                  'privacy_active': false,
                  'view_only': true,
                  'expires_at': futureExp,
                },
              ],
            },
          }),
        ),
        postOverride: (uri, {headers, body}) async {
          posted.add({
            'path': uri.path,
            'body': jsonDecode(body ?? '{}'),
          });
          return const KapiDeviceManageHttpResponse(200, '{"queued":true}');
        },
      );

      await store.refresh(force: true);
      expect(store.sessionCountFor('20108820'), 2);
      expect(store.sessionsFor('20108820')[0].connId, 'b-1');
      expect(store.sessionsFor('20108820')[1].viewOnly, isTrue);

      final okOne = await store.disconnectSession('20108820', connId: 'b-2');
      expect(okOne, isTrue);
      expect(posted.last['path'], '/api/active-session/disconnect');
      expect(posted.last['body'], {
        'target_peer_id': '20108820',
        'all': false,
        'conn_id': 'b-2',
      });

      final okAll = await store.disconnectSession('20108820', all: true);
      expect(okAll, isTrue);
      expect(posted.last['body'], {
        'target_peer_id': '20108820',
        'all': true,
      });
    });

    testWidgets('showKapiMultiSessionJoinDialog lets user pick Takeover, CoConnect, or ViewOnly',
        (tester) async {
      KapiJoinMode? chosen;
      final live = [
        KapiActiveSessionInfo(
          connId: 'b-1',
          isSelfAccount: true,
          isOwnerControlled: true,
          controllerName: 'MacBook Pro',
          controllerPlatform: 'macOS',
          privacyActive: true,
          expiresAt: futureExp,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  chosen = await showKapiMultiSessionJoinDialog(
                    context,
                    deviceTitle: "Yomi's iMac",
                    activeSessions: live,
                    myPeerId: '484637620',
                    isZh: true,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_multi_session_join_dialog')),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_join_mode_co_connect_btn')));
      await tester.pumpAndSettle();
      expect(chosen, KapiJoinMode.coConnect);

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kapi_join_mode_view_only_btn')));
      await tester.pumpAndSettle();
      expect(chosen, KapiJoinMode.viewOnly);

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kapi_join_mode_takeover_btn')));
      await tester.pumpAndSettle();
      expect(chosen, KapiJoinMode.takeover);
    });

    testWidgets('showKapiPeerJoinedBanner displays real-time peer joined notice and dismisses',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          builder: BotToastInit(),
          navigatorObservers: [BotToastNavigatorObserver()],
          home: Scaffold(
            body: ElevatedButton(
              onPressed: () {
                showKapiPeerJoinedBanner(
                  info: const KapiPeerJoinedInfo(
                    byName: 'iPhone 16',
                    byPlatform: 'iOS',
                    sameAccount: true,
                    viewOnly: true,
                    activeCount: 2,
                  ),
                  isZh: true,
                );
              },
              child: const Text('Notify'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Notify'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('kapi_peer_joined_banner')), findsOneWidget);
      expect(
        find.text('你的 iPhone 16 已以仅观看模式接入（当前 2 台在线）'),
        findsOneWidget,
      );
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_peer_joined_banner')), findsNothing);
    });

    testWidgets('KapiOwnerTakeoverConfirmDialog renders 4 clean actions without overflow on narrow mobile',
        (tester) async {
      String? picked;
      await tester.binding.setSurfaceSize(const Size(375, 667));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiOwnerTakeoverConfirmDialog(
              title: '设备正在被使用',
              message: '你的 MacBook Pro 正在控制这台设备，请选择接入方式',
              isZh: true,
              onTakeOver: () => picked = 'takeover',
              onCoConnect: () => picked = 'co_connect',
              onViewOnly: () => picked = 'view_only',
              onCancel: () => picked = 'cancel',
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('kapi_owner_takeover_confirm_dialog')),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_owner_takeover_view_only_btn')));
      expect(picked, 'view_only');
      await tester.tap(find.byKey(const Key('kapi_owner_takeover_co_connect_btn')));
      expect(picked, 'co_connect');
      await tester.tap(find.byKey(const Key('kapi_owner_takeover_confirm_btn')));
      expect(picked, 'takeover');
    });
  });

  group('CM empty-close takeover safety', () {
    test('ServerModel defaults closingDueToEmpty to false and cancelEmptyClose resets it',
        () {
      TestWidgetsFlutterBinding.ensureInitialized();
      platformFFI.setBindingForTesting(_CmTestBinding());
      isTest = true;
      final model = ServerModel(WeakReference(_FakeFFI()));
      expect(model.closingDueToEmpty, isFalse);
      model.cancelEmptyClose();
      expect(model.closingDueToEmpty, isFalse);
    });
  });
}
