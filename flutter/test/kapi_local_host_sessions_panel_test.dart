import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_home_view.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_local_host_sessions_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/models/kapi_assist_service.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_test/flutter_test.dart';

const _payload = '''
[
  {"conn_id":"42","state":"controlling","controller_name":" Studio ",
   "controller_peer_id":"123 456 789","controller_platform":"ios",
   "actor_name":"Alex","peer_addr":"10.0.0.1","transport":"udp_relay",
   "connected_at_epoch_secs":"1700000000"},
  {"conn_id":7,"state":"connecting","controller_platform":"ANDROID",
   "actor_name":"Casey","transport":"tcp_relay","connected_at_epoch_secs":1700000001.5},
  {"conn_id":8,"state":"view_only","controller_platform":"Darwin",
   "controller_peer_id":"123456","transport":"wss_relay","privacy_active":true,
   "co_connect":true,"connected_at_epoch_secs":1700000002},
  {"conn_id":9,"state":"file_transfer","controller_platform":"windows",
   "peer_addr":"10.0.0.2","transport":"direct","view_only":true},
  {"conn_id":10,"state":"controlling","controller_platform":"Linux",
   "transport":"webrtc","co_connect":true},
  {"conn_id":11,"state":"port_forward","controller_platform":"web","transport":""},
  {"conn_id":12,"state":"camera","controller_platform":"Custom","transport":"LAN"},
  {"conn_id":13,"state":"terminal","connected_at_epoch_secs":"bad"}
]
''';
final _sessions = KapiLocalHostSession.parseJson(_payload);
final _now = DateTime.fromMillisecondsSinceEpoch(1700000065000);

Finder _key(String key) => find.byKey(Key(key));
final _panel = _key('kapi_local_host_sessions_panel');
final _summary = _key('kapi_local_host_sessions_summary');
final _empty = _key('kapi_local_host_sessions_empty');
final _all = _key('kapi_local_host_disconnect_all_btn');
final _one = _key('kapi_local_host_disconnect_btn_42');
final _capsule = _key('kapi_home_controlled_capsule');

Widget _wrap(
  Widget child, {
  double width = 620,
  Brightness brightness = Brightness.light,
}) {
  return MaterialApp(
    theme: ThemeData(brightness: brightness),
    themeAnimationDuration: Duration.zero,
    home: Scaffold(body: SizedBox(width: width, child: child)),
  );
}

void main() {
  group('KapiLocalHostSession', () {
    test(
        'ignores bad payloads and invalid connection IDs without losing valid rows',
        () {
      for (final raw in ['', ' ', '{', '{}', 'null', 'true', '[]']) {
        expect(KapiLocalHostSession.parseJson(raw), isEmpty, reason: raw);
      }
      final parsed = KapiLocalHostSession.parseJson(
        '[null,{},false,{"conn_id":3.5},{"conn_id":"all"},{"conn_id":" 42 "},'
        '{"conn_id":""},{"conn_id":7,"connected_at_epoch_secs":"NaN"}]',
      );
      expect(parsed.map((s) => s.connId), [42, 7]);
      expect(parsed.last.connectedAtEpochSecs, 0);
    });

    test(
        'reads the frozen payload, compares snapshots and labels every platform and transport',
        () {
      expect(_sessions, hasLength(8));
      expect(_sessions, KapiLocalHostSession.parseJson(_payload));
      expect(
          _sessions
              .toSet()
              .contains(KapiLocalHostSession.parseJson(_payload).first),
          isTrue);
      expect(
          _sessions.first,
          isNot(KapiLocalHostSession.parseJson(
                  _payload.replaceFirst('Alex', 'Sam'))
              .first));
      expect(_sessions.first.controllerPeerId, '123456789');
      expect(_sessions.map((s) => s.state), [
        'controlling',
        'connecting',
        'view_only',
        'file_transfer',
        'controlling',
        'port_forward',
        'camera',
        'terminal',
      ]);
      expect(_sessions.map((s) => s.connectedAtEpochSecs), [
        1700000000,
        1700000001,
        1700000002,
        0,
        0,
        0,
        0,
        0,
      ]);
      expect(_sessions[2].privacyActive, isTrue);
      expect(_sessions[2].coConnect, isTrue);
      expect(_sessions[3].viewOnly, isTrue);
      expect(_sessions.map((s) => s.platformLabel), [
        'iOS',
        'Android',
        'macOS',
        'Windows',
        'Linux',
        'Web',
        'Custom',
        'Other'
      ]);
      expect(_sessions.map((s) => s.platformIcon), [
        Icons.phone_iphone_rounded,
        Icons.phone_android_rounded,
        Icons.laptop_mac_rounded,
        Icons.desktop_windows_rounded,
        Icons.computer_rounded,
        Icons.language_rounded,
        Icons.devices_other_rounded,
        Icons.devices_other_rounded,
      ]);
      expect(_sessions.map((s) => s.transportLabel(isZh: false)), [
        'UDP Relay',
        'TCP Relay',
        'WSS Relay',
        'Direct',
        'WebRTC',
        '',
        'LAN',
        '',
      ]);
      expect(_sessions.map((s) => s.transportLabel(isZh: true)), [
        'UDP 中继',
        'TCP 中继',
        'WSS 中继',
        '直连',
        'WebRTC',
        '',
        'LAN',
        '',
      ]);
    });

    test(
        'chooses name, actor, peer ID, address or localized fallback without duplicate subtitles',
        () {
      expect(_sessions.take(5).map((s) => s.displayTitle(isZh: false)),
          ['Studio', 'Casey', '123 456', '10.0.0.2', 'Controller #10']);
      expect(_sessions[4].displayTitle(isZh: true), '控制端 #10');
      expect(_sessions.first.subtitleText(isZh: false),
          '123 456 789 · Alex · 10.0.0.1');
      for (final s in _sessions.skip(1)) {
        expect(s.subtitleText(isZh: true), isEmpty);
      }
    });

    test(
        'formats elapsed time, including the hour boundary and future timestamps',
        () {
      String elapsed(int seconds) =>
          formatKapiLocalHostDuration(1700000065 - seconds, _now);
      expect(formatKapiLocalHostDuration(0, _now), '');
      expect(formatKapiLocalHostDuration(-1, _now), '');
      expect(elapsed(-5), '00:00');
      expect(elapsed(65), '01:05');
      expect(elapsed(3599), '59:59');
      expect(elapsed(3600), '01:00:00');
      expect(elapsed(3661), '01:01:01');
      expect(elapsed(360000), '100:00:00');
    });

    test('state and transport labels tolerate case and whitespace', () {
      const session = KapiLocalHostSession(
        connId: 42,
        state: ' ViEw_OnLy ',
        transport: ' UDP_RELAY ',
      );
      expect(formatKapiLocalHostSessionsSummary([session], isZh: true),
          '当前有 1 台控制端连入 · 1 台仅观看');
      expect(session.transportLabel(isZh: false), 'UDP Relay');
    });

    test('summaries count each controller once in both languages', () {
      String summary(int count, bool zh) =>
          formatKapiLocalHostSessionsSummary(_sessions.take(count).toList(),
              isZh: zh);
      expect(summary(0, true), '当前无控制端连入');
      expect(summary(0, false), 'No incoming controllers');
      expect(summary(1, true), '当前有 1 台控制端连入 · 1 台控制中');
      expect(summary(1, false), '1 incoming controller · 1 controlling');
      expect(summary(2, true), '当前有 2 台控制端连入 · 1 台控制中 · 1 台连接中');
      expect(summary(8, true),
          '当前有 8 台控制端连入 · 2 台控制中 · 1 台连接中 · 1 台仅观看 · 1 台文件传输 · 1 台端口转发 · 1 台摄像头 · 1 台终端');
      expect(summary(8, false),
          '8 incoming controllers · 2 controlling · 1 connecting · 1 view only · 1 file transfer · 1 port forward · 1 camera · 1 terminal');
    });
  });

  group('KapiLocalHostSessionsPanel', () {
    for (final brightness in Brightness.values) {
      final zh = brightness == Brightness.dark;
      testWidgets('empty and single controller in $brightness', (tester) async {
        Widget panel([List<KapiLocalHostSession>? sessions]) => _wrap(
              KapiLocalHostSessionsPanel(
                sessions: sessions,
                isZhOverride: zh,
                nowProvider: () => _now,
              ),
              brightness: brightness,
            );

        await tester.pumpWidget(panel());
        expect(_panel, findsOneWidget);
        expect(_empty, findsOneWidget);
        expect(tester.widget<Text>(_summary).data,
            zh ? '当前无控制端连入' : 'No incoming controllers');
        expect(_all, findsNothing);
        await tester.pumpWidget(panel([_sessions.first]));
        expect(_empty, findsNothing);
        expect(_key('kapi_local_host_session_row_42'), findsOneWidget);
        expect(find.text('Studio'), findsOneWidget);
        expect(find.text('123 456 789 · Alex · 10.0.0.1'), findsOneWidget);
        expect(find.text(zh ? '控制中' : 'Controlling'), findsOneWidget);
        expect(find.text('01:05'), findsOneWidget);
        await tester.pumpWidget(panel(const []));
        expect(_empty, findsOneWidget);
        expect(_one, findsNothing);
        await tester.pumpWidget(_wrap(const KapiLocalHostSessionsPanel(
          showEmptyState: false,
        )));
        expect(_panel, findsNothing);
      });

      testWidgets(
          'mixed badges, ticking duration and disconnects in $brightness',
          (tester) async {
        var now = _now;
        final targets = <String>[];
        await tester.pumpWidget(_wrap(
          KapiLocalHostSessionsPanel(
            sessions: _sessions,
            isZhOverride: zh,
            nowProvider: () => now,
            disconnectSession: (target) async => targets.add(target),
          ),
          brightness: brightness,
        ));
        for (final s in _sessions) {
          expect(
              _key('kapi_local_host_session_row_${s.connId}'), findsOneWidget);
          expect(find.text(s.platformLabel), findsOneWidget);
          if (s.transport.isNotEmpty) {
            expect(find.text(s.transportLabel(isZh: zh)), findsOneWidget);
          }
        }
        final badges = zh
            ? ['连接中', '控制中', '仅观看', '隐私屏', '文件传输', '端口转发', '摄像头', '终端']
            : [
                'Connecting',
                'Controlling',
                'View only',
                'Privacy',
                'File transfer',
                'Port forward',
                'Camera',
                'Terminal'
              ];
        for (final badge in badges) {
          expect(find.text(badge), findsOneWidget);
        }
        final coControl = find.text(zh ? '协同控制' : 'Co-control');
        final viewOnly = find.text(zh ? '仅观看' : 'View only');
        final controller = _key('kapi_local_host_session_row_10');
        final viewer = _key('kapi_local_host_session_row_8');
        expect(coControl, findsOneWidget);
        expect(find.descendant(of: controller, matching: coControl),
            findsOneWidget);
        expect(find.descendant(of: viewer, matching: viewOnly), findsOneWidget);
        expect(find.descendant(of: viewer, matching: coControl), findsNothing);
        expect(
          find.descendant(
            of: _all,
            matching: find.text(zh ? '全部断开' : 'Disconnect all'),
          ),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);
        final duration = _key('kapi_local_host_duration_42');
        expect(tester.widget<Text>(duration).data, '01:05');
        expect(_key('kapi_local_host_duration_9'), findsNothing);
        now = now.add(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 2));
        expect(tester.widget<Text>(duration).data, '01:07');
        await tester.tap(_one);
        await tester.pump();
        await tester.tap(_all);
        await tester.pump();
        expect(targets, ['42', 'all']);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('the shared clock stops for untimed, collapsed or empty rows',
        (tester) async {
      var reads = 0;
      Widget panel(List<KapiLocalHostSession> sessions,
              {bool expanded = true}) =>
          _wrap(KapiLocalHostSessionsPanel(
            sessions: sessions,
            expanded: expanded,
            nowProvider: () => _now.add(Duration(seconds: reads++)),
          ));

      await tester.pumpWidget(panel(_sessions));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.widget<Text>(_key('kapi_local_host_duration_42')).data,
          '01:06');
      expect(tester.widget<Text>(_key('kapi_local_host_duration_7')).data,
          '01:05');
      await tester.pumpWidget(panel([_sessions.last]));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(panel(_sessions, expanded: false));
      await tester.pump(const Duration(seconds: 3));
      expect(reads, 2);
      await tester.pumpWidget(panel(_sessions));
      await tester.pumpWidget(panel(const []));
      await tester.pump(const Duration(seconds: 3));
      expect(reads, 3);
    });

    testWidgets(
        'failed polls retain the last snapshot until a successful empty poll',
        (tester) async {
      var calls = 0;
      final targets = <String>[];
      await tester.pumpWidget(_wrap(KapiLocalHostSessionsPanel(
        fetchSessions: () async {
          calls++;
          if (calls == 1 || calls == 3) {
            throw StateError('temporarily unavailable');
          }
          if (calls == 4) return [];
          return [_sessions.first];
        },
        disconnectSession: (target) async {
          targets.add(target);
          throw StateError('disconnect failed');
        },
      )));
      await tester.pump();
      expect(calls, 1);
      expect(_empty, findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 2);
      expect(_one, findsOneWidget);
      await tester.tap(_one);
      await tester.pump();
      expect(targets, ['42']);
      expect(calls, 3);
      expect(_one, findsOneWidget);
      expect(_empty, findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(calls, 4);
      expect(_empty, findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(_one, findsOneWidget);
      await tester.tap(_all);
      await tester.pump();
      expect(targets, ['42', 'all']);
      expect(calls, 6);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 6));
      expect(calls, 6);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'coalesces refreshes during a slow poll and suppresses duplicate disconnects',
        (tester) async {
      final slow = Completer<List<KapiLocalHostSession>>();
      final disconnect = Completer<void>();
      final targets = <String>[];
      var calls = 0;
      await tester.pumpWidget(_wrap(KapiLocalHostSessionsPanel(
        fetchSessions: () async {
          calls++;
          if (calls == 1) return _sessions.take(2).toList();
          if (calls == 2) return slow.future;
          if (calls == 3) throw StateError('follow-up failed');
          return [];
        },
        disconnectSession: (target) {
          targets.add(target);
          return disconnect.future;
        },
      )));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(calls, 2);
      await tester.tap(_one);
      await tester.tap(_one);
      await tester.tap(_key('kapi_local_host_disconnect_btn_7'));
      await tester.tap(_all);
      await tester.pump();
      expect(targets, ['42', '7']);
      disconnect.complete();
      await tester.pump();
      expect(calls, 2);
      await tester.tap(_one);
      await tester.tap(_key('kapi_local_host_disconnect_btn_7'));
      expect(targets, ['42', '7']);
      slow.complete(_sessions);
      await tester.pump();
      expect(calls, 3);
      expect(_one, findsOneWidget);
      await tester.tap(_all);
      await tester.pump();
      expect(targets, ['42', '7', 'all']);
      expect(calls, 4);
      expect(_empty, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('stopping polling releases callers waiting for a queued refresh',
        () async {
      const interval = Duration(seconds: 2);
      for (final disposeDuringFollowUp in [false, true]) {
        final first = Completer<List<KapiLocalHostSession>>();
        final followUp = Completer<List<KapiLocalHostSession>>();
        final poller = KapiLocalHostSessionsPoller(
            () => fail('a stopped poll must not publish a snapshot'));
        addTearDown(poller.dispose);
        var calls = 0;
        poller.update(
            () => ++calls == 1 ? first.future : followUp.future, interval);
        final waiting = Future.wait([poller.refresh(), poller.refresh()]);
        if (disposeDuringFollowUp) {
          first.complete(_sessions);
          await Future<void>.delayed(Duration.zero);
          expect(calls, 2);
          poller.dispose();
        } else {
          poller.update(null, interval);
        }
        await waiting.timeout(const Duration(seconds: 1));
        if (!first.isCompleted) first.complete(_sessions);
        followUp.complete(_sessions);
        await Future<void>.delayed(Duration.zero);
        expect(calls, disposeDuringFollowUp ? 2 : 1);
      }
    });

    testWidgets(
        'controlled input overrides polling and discards late results after changes or disposal',
        (tester) async {
      final first = Completer<List<KapiLocalHostSession>>();
      final last = Completer<List<KapiLocalHostSession>>();
      var calls = 0;
      Future<List<KapiLocalHostSession>> fetch() {
        calls++;
        return calls == 1 ? first.future : last.future;
      }

      Widget panel([List<KapiLocalHostSession>? sessions]) => _wrap(
            KapiLocalHostSessionsPanel(
              sessions: sessions,
              fetchSessions: fetch,
              pollInterval: const Duration(seconds: 1),
            ),
          );
      await tester.pumpWidget(panel());
      await tester.pumpWidget(panel([_sessions.first]));
      first.complete([]);
      await tester.pump(const Duration(seconds: 3));
      expect(calls, 1);
      expect(_one, findsOneWidget);
      await tester.pumpWidget(panel());
      expect(calls, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      last.complete(_sessions);
      await tester.pump(const Duration(seconds: 3));
      expect(calls, 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '252px compact rows wrap long labels and disconnect without overflow',
        (tester) async {
      final targets = <String>[];
      await tester.pumpWidget(_wrap(
        KapiLocalHostSessionsPanel(
          compact: true,
          sessions: [
            ..._sessions,
            KapiLocalHostSession(
              connId: 14,
              viewOnly: true,
              controllerName: 'Name' * 40,
              actorName: 'Actor' * 40,
              controllerPlatform: 'Device' * 40,
              transport: 'Route' * 40,
            ),
          ],
          disconnectSession: (target) async => targets.add(target),
        ),
        width: 252,
      ));
      expect(tester.getSize(_panel).width, 252);
      expect(find.text('View only'), findsNWidgets(2));
      await tester.tap(_one);
      await tester.pump();
      expect(targets, ['42']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('KapiDesktopHomeContent local controllers', () {
    late IDTextEditingController id;
    setUp(() {
      id = IDTextEditingController();
      kapiTranslateOverride = (key) => key;
    });
    tearDown(() {
      id.dispose();
      kapiTranslateOverride = null;
    });

    Widget home({
      List<KapiLocalHostSession>? sessions,
      Future<List<KapiLocalHostSession>> Function()? fetch,
      Future<void> Function(String target)? disconnect,
      bool incoming = false,
      bool outgoing = false,
      bool stopped = false,
      double width = 800,
      KapiPeerEntry? device,
      KapiGuestAssistSession? guest,
      Duration interval = const Duration(seconds: 2),
    }) =>
        _wrap(
          KapiDesktopHomeContent(
            serverId: '360 934 354',
            password: 'secret',
            showOneTimePassword: true,
            passwordVisible: false,
            isIncomingOnly: incoming,
            isOutgoingOnly: outgoing,
            disableSettings: incoming,
            serviceStopped: stopped,
            serviceStatus: SvcStatus.ready,
            systemError: '',
            isLoggedIn: device != null,
            myDevices: [if (device != null) device],
            onRefreshDevices: () {},
            guestAssistSession: guest,
            idController: id,
            onCopyId: () {},
            onCopyPassword: () {},
            onTogglePasswordVisible: () {},
            onRefreshPassword: () {},
            onOpenSettings: () {},
            onOpenSafetySettings: () {},
            onStartService: () {},
            onConnect: (_, __) {},
            embeddedSettingsBuilder: (_, __) => const SizedBox.shrink(),
            localHostSessions: sessions,
            fetchLocalHostSessions: fetch,
            disconnectLocalHostSession: disconnect,
            localHostSessionsPollInterval: interval,
            localHostSessionsNowProvider: () => _now,
          ),
          width: incoming ? 280 : width,
        );

    testWidgets('active capsule fits beside refresh, login and device status',
        (tester) async {
      for (final width in [560.0, 620.0]) {
        await tester.pumpWidget(home(
          width: width,
          sessions: _sessions,
          stopped: true,
        ));
        expect(find.text('8 connected'), findsOneWidget);
        expect(_key('kapi_home_header_sso_btn'), findsOneWidget);
        expect(tester.getRect(_key('kapi_home_header_status_badge')).right,
            lessThanOrEqualTo(width - 18));
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(home(
        device: KapiPeerEntry(
          peer: Peer.fromJson({'id': '360934354', 'alias': 'Workstation'}),
          sourceTab: PeerTabIndex.ab,
          tag: '',
          online: true,
          isSelf: true,
        ),
        sessions: _sessions,
        stopped: true,
      ));
      expect(_key('kapi_detail_workspace'), findsOneWidget);
      expect(_capsule, findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'empty home keeps status aligned and the capsule opens and re-expands the host panel from Settings',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
      final badge = _key('kapi_home_header_status_badge');
      await tester.pumpWidget(home());
      expect(_capsule, findsNothing);
      expect(tester.getRect(badge).right, 800 - 18);
      await tester.tap(_key('kapi_home_nav_host'));
      await tester.pump();
      expect(_empty, findsOneWidget);
      await tester.pumpWidget(home(sessions: _sessions.take(2).toList()));
      expect(_capsule, findsOneWidget);
      expect(find.text('正在被 2 台设备连接'), findsOneWidget);
      expect(
          tester.getRect(_capsule).right, lessThan(tester.getRect(badge).left));
      expect(_one, findsOneWidget);
      await tester.tap(_summary);
      await tester.pump();
      expect(_one, findsNothing);
      await tester.tap(_key('kapi_home_sidebar_settings_btn'));
      await tester.pump();
      expect(_key('kapi_embedded_settings_body'), findsOneWidget);
      expect(_panel, findsNothing);
      expect(_capsule, findsOneWidget);
      await tester.pumpWidget(home(sessions: [_sessions.first]));
      expect(find.text('正在被 1 台设备连接'), findsOneWidget);
      await tester.tap(_capsule);
      await tester.pump();
      expect(_key('kapi_home_local_host_view'), findsOneWidget);
      expect(_panel, findsOneWidget);
      expect(_one, findsOneWidget);
      expect(find.text('01:05'), findsOneWidget);
      await tester.pumpWidget(home(sessions: const []));
      expect(_capsule, findsNothing);
      expect(_empty, findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'one home poll updates the header and panel and immediately refreshes each disconnect',
        (tester) async {
      var calls = 0;
      var current = <KapiLocalHostSession>[];
      final targets = <String>[];
      await tester.pumpWidget(home(
        fetch: () async {
          calls++;
          return current;
        },
        disconnect: (target) async {
          targets.add(target);
          current = target == 'all' ? [] : current.skip(1).toList();
        },
      ));
      await tester.pump();
      expect(calls, 1);
      expect(_capsule, findsNothing);
      current = _sessions.take(2).toList();
      await tester.pump(const Duration(seconds: 2));
      expect(calls, 2);
      expect(find.text('2 connected'), findsOneWidget);
      await tester.tap(_capsule);
      await tester.pumpAndSettle();
      expect(_panel, findsOneWidget);
      expect(_one.hitTestable(), findsOneWidget);
      expect(calls, 2);
      await tester.tap(_one);
      await tester.pump();
      expect(calls, 3);
      expect(_one, findsNothing);
      expect(find.text('1 connected'), findsOneWidget);
      await tester.tap(_all);
      await tester.pump();
      expect(calls, 4);
      expect(targets, ['42', 'all']);
      expect(_capsule, findsNothing);
      expect(_empty, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 6));
      expect(calls, 4);
    });

    testWidgets(
        'disconnect all stays guarded through the slow poll and its follow-up',
        (tester) async {
      var calls = 0;
      final slow = Completer<List<KapiLocalHostSession>>();
      final followUp = Completer<List<KapiLocalHostSession>>();
      final disconnect = Completer<void>();
      final targets = <String>[];
      Future<List<KapiLocalHostSession>> fetch() async {
        calls++;
        if (calls == 1) return [_sessions.first];
        if (calls == 2) return slow.future;
        if (calls == 3) return followUp.future;
        return [];
      }

      await tester.pumpWidget(home(
        fetch: fetch,
        interval: const Duration(seconds: 1),
        disconnect: (target) {
          targets.add(target);
          return disconnect.future;
        },
      ));
      await tester.pump();
      await tester.tap(_capsule);
      await tester.pump(const Duration(seconds: 3));
      expect(calls, 2);
      await tester.tap(_all);
      await tester.tap(_all);
      await tester.tap(_one);
      expect(targets, ['all']);
      disconnect.complete();
      await tester.pump();
      expect(calls, 2);
      await tester.tap(_all);
      expect(targets, ['all']);
      slow.complete(_sessions);
      await tester.pump();
      expect(calls, 3);
      await tester.tap(_all);
      expect(targets, ['all']);
      followUp.complete([]);
      await tester.pump();
      expect(_empty, findsOneWidget);
      await tester.pumpWidget(home(fetch: fetch, outgoing: true));
      await tester.pump(const Duration(seconds: 4));
      expect(calls, 3);
      await tester
          .pumpWidget(home(fetch: fetch, outgoing: true, sessions: _sessions));
      expect(_capsule, findsNothing);
      expect(_panel, findsNothing);
      await tester.pumpWidget(home(fetch: fetch, sessions: [_sessions.first]));
      expect(_capsule, findsOneWidget);
      expect(calls, 3);
      await tester.pumpWidget(home(fetch: fetch));
      await tester.pump();
      expect(calls, 4);
      expect(_capsule, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
        'host navigation shows an active dot without overriding the service warning',
        (tester) async {
      Finder dot(Color color) => find.descendant(
            of: _key('kapi_home_nav_host'),
            matching: find.byWidgetPredicate((widget) {
              if (widget is! Container) return false;
              final decoration = widget.decoration;
              return decoration is BoxDecoration &&
                  decoration.shape == BoxShape.circle &&
                  decoration.color == color;
            }),
          );
      const p = KapiDesktopPalette.light;
      await tester.pumpWidget(home(sessions: _sessions));
      expect(dot(p.green), findsOneWidget);
      await tester.pumpWidget(home(sessions: _sessions, stopped: true));
      expect(dot(p.green), findsNothing);
      expect(dot(p.amber), findsOneWidget);
      expect(_capsule, findsOneWidget);
    });

    testWidgets(
        'incoming-only capsule scrolls to offscreen controls and reopens them',
        (tester) async {
      const size = Size(280, 220);
      final viewport = Offset.zero & size;
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final targets = <String>[];
      await tester.pumpWidget(home(incoming: true));
      expect(_capsule, findsNothing);
      expect(_panel, findsNothing);
      await tester.pumpWidget(home(
        incoming: true,
        stopped: true,
        sessions: _sessions,
        disconnect: (target) async => targets.add(target),
      ));
      expect(find.text('8 active'), findsOneWidget);
      expect(tester.getSize(_panel).width, 252);
      expect(_key('kapi_local_host_session_row_13'), findsOneWidget);
      expect(tester.getTopLeft(_panel).dy, greaterThanOrEqualTo(size.height));
      expect(_one.hitTestable(), findsNothing);
      await tester.tap(_capsule);
      await tester.pumpAndSettle();
      expect(tester.getRect(_panel).overlaps(viewport), isTrue);
      expect(_one.hitTestable(), findsOneWidget);
      await tester.tap(_one);
      await tester.pump();
      expect(targets, ['42']);
      await tester.tapAt(tester.getRect(_summary).intersect(viewport).center);
      await tester.pump();
      expect(_one, findsNothing);
      await tester.dragFrom(viewport.center, const Offset(0, 400));
      await tester.pumpAndSettle();
      await tester.tap(_capsule);
      await tester.pumpAndSettle();
      expect(_one.hitTestable(), findsOneWidget);
      expect(_key('kapi_home_local_host_view'), findsNothing);
      expect(_all.hitTestable(), findsOneWidget);
      await tester.tap(_all);
      await tester.pump();
      expect(targets, ['42', 'all']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(home(incoming: true, sessions: const []));
      expect(_panel, findsNothing);
    });

    testWidgets(
        'guest waiting view preserves idle layout and exposes incoming sessions',
        (tester) async {
      const guest = KapiGuestAssistSession(
        assistId: 'guest',
        direction: kAssistDirectionEmployeeToGuest,
        creatorDisplayName: 'Casey',
        expiresAt: '2099-01-01T00:00:00Z',
        provisionedIdServer: '',
        provisionedApiServer: '',
      );
      await tester.pumpWidget(home(guest: guest));
      expect(_key('kapi_guest_workspace_waiting_card'), findsOneWidget);
      expect(_panel, findsNothing);
      final targets = <String>[];
      await tester.pumpWidget(home(
        guest: guest,
        sessions: [_sessions.first],
        disconnect: (target) async => targets.add(target),
      ));
      expect(_one, findsOneWidget);
      await tester.ensureVisible(_one);
      await tester.pump();
      await tester.tap(_one);
      await tester.pump();
      expect(targets, ['42']);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
