import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/peer_transfer.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_test/flutter_test.dart';

Peer _makePeer(
  String id, {
  String alias = '',
  String username = 'user',
  String hostname = 'host',
  String platform = 'Windows',
  bool online = false,
}) {
  final peer = Peer(
    id: id,
    hash: 'secret_hash',
    password: 'secret_password',
    username: username,
    hostname: hostname,
    platform: platform,
    alias: alias,
    tags: [],
    forceAlwaysRelay: false,
    rdpPort: '',
    rdpUsername: '',
    loginName: '',
    device_group_name: '',
    note: '',
  );
  peer.online = online;
  return peer;
}

void main() {
  group('Peer transfer codec', () {
    test('round-trips Chinese aliases & metadata without ever encoding passwords', () {
      final input = [
        const TransferPeer(
          id: '153 913 802',
          alias: '家里主力Win',
          username: 'yangc',
          hostname: 'desktop-gbirlcl',
          platform: 'Windows',
          fav: true,
        ),
        const TransferPeer(
          id: '124562959',
          alias: 'M5-Mac',
          username: 'zhangyang10',
          hostname: '60412684m',
          platform: 'Mac OS',
          fav: false,
        ),
      ];

      final encoded = encodePeerTransferList(input);
      expect(encoded.startsWith(kLumePeersSharePrefix), isTrue);

      // Verify raw JSON never contains password or hash keys.
      final rawJson = utf8.decode(
        base64Decode(encoded.substring(kLumePeersSharePrefix.length)),
      );
      expect(rawJson.contains('password'), isFalse);
      expect(rawJson.contains('hash'), isFalse);

      final decoded = decodePeerTransferList('  $encoded \n');
      expect(decoded, isNotNull);
      expect(decoded!.length, 2);
      expect(decoded[0].id, '153913802');
      expect(decoded[0].alias, '家里主力Win');
      expect(decoded[0].username, 'yangc');
      expect(decoded[0].hostname, 'desktop-gbirlcl');
      expect(decoded[0].platform, 'Windows');
      expect(decoded[0].fav, isTrue);
      expect(decoded[1].id, '124562959');
      expect(decoded[1].fav, isFalse);
    });

    test('returns null on invalid or non-LumeDesk clipboard strings', () {
      expect(decodePeerTransferList(''), isNull);
      expect(decodePeerTransferList('153 913 802'), isNull);
      expect(decodePeerTransferList('LDPEERS:not-valid-base64!!!'), isNull);
      expect(decodePeerTransferList('LDPEERS:'), isNull);
    });
  });

  group('buildExportPeerList', () {
    test('deduplicates favorites/recent/imported and appends self device ID', () {
      final favWin = _makePeer('153913802', alias: 'Win', platform: 'Windows');
      final recentWin = _makePeer('153913802', alias: 'Win', platform: 'Windows');
      final recentUbuntu =
          _makePeer('289873391', alias: 'Home-Ubuntu', platform: 'Linux');
      const importedMac = TransferPeer(
        id: '124562959',
        alias: 'M5-Mac',
        platform: 'Mac OS',
        fav: true,
      );
      const selfAndroid = TransferPeer(
        id: '777888999',
        alias: 'Android-手机A',
        hostname: 'Android-手机A',
        platform: 'Android',
      );

      final exported = buildExportPeerList(
        favPeers: [favWin],
        recentPeers: [recentWin, recentUbuntu],
        importedPeers: const [importedMac],
        selfDevice: selfAndroid,
      );

      expect(
        exported.map((e) => e.id).toList(),
        ['153913802', '124562959', '289873391', '777888999'],
      );
      expect(exported[0].fav, isTrue);
      expect(exported[1].fav, isTrue);
      expect(exported[2].fav, isFalse);
      expect(exported[3].fav, isFalse);
      expect(exported[3].alias, 'Android-手机A');
    });

    test('exports pinned account peers without credentials or duplicates', () {
      final shared = _makePeer('shared', alias: 'Team')
        ..password = 'test-book-secret'
        ..hash = 'test-hash';
      final list = buildExportPeerList(
        favPeers: [],
        recentPeers: [_makePeer('local', alias: 'Local alias')],
        favoriteIds: {'shared', 'local', 'absent'},
        accountPeers: [shared, _makePeer('unpinned'), _makePeer('local'), shared],
      );
      expect(list.map((p) => p.id), ['shared', 'local']);
      expect(list.every((p) => p.fav), isTrue);
      expect(list.last.alias, 'Local alias');
      final encoded = encodePeerTransferList(list);
      final payload = jsonDecode(utf8.decode(
          base64Decode(encoded.substring(kLumePeersSharePrefix.length))));
      expect(payload['peers'].first, {
        'id': 'shared', 'a': 'Team', 'u': 'user', 'h': 'host',
        'p': 'Windows', 'f': 1,
      });
    });

    test('skips placeholder or empty self device ID', () {
      final exported = buildExportPeerList(
        favPeers: const [],
        recentPeers: [_makePeer('153913802', alias: 'Win')],
        selfDevice: const TransferPeer(id: '...', alias: 'Android'),
      );
      expect(exported.map((e) => e.id).toList(), ['153913802']);
    });
  });

  group('buildPeerImportPlan', () {
    test(
        'filters out self ID, preserves existing aliases, merges favorites, and adds new devices incrementally',
        () {
      final existing = [
        _makePeer('153913802', alias: '家里主力Win'),
        _makePeer('222333444', alias: ''),
        _makePeer('555666777', alias: '公司测试机'),
      ];
      final existingFavs = <String>{'555666777'};

      final incoming = [
        // Existing with custom alias -> keep '家里主力Win', sync fav -> true
        const TransferPeer(id: '153913802', alias: 'Win', fav: true),
        // Existing with empty alias -> fill alias '新补别名'
        const TransferPeer(id: '222333444', alias: '新补别名', fav: false),
        // Existing already fav, incoming fav=false -> must NOT remove fav
        const TransferPeer(id: '555666777', alias: 'Test', fav: false),
        // New device -> added directly with fav=true
        const TransferPeer(
            id: '124562959', alias: 'M5-Mac', platform: 'Mac OS', fav: true),
        // Current device's own ID (with spaces) -> automatically skipped!
        const TransferPeer(id: '999 111 222', alias: '我的iPhone', fav: true),
        // Duplicate of new device inside same payload -> merged cleanly
        const TransferPeer(id: '124562959', alias: 'OtherName', fav: false),
      ];

      final plan = buildPeerImportPlan(
        incoming: incoming,
        existingPeers: existing,
        existingFavIds: existingFavs,
        selfId: '999111222',
      );

      expect(plan.skippedSelfCount, 1);
      expect(plan.items.length, 4);
      expect(plan.newCount, 1);
      expect(plan.existingCount, 3);
      expect(plan.favMergedCount, 2); // 153913802 + 124562959

      final win = plan.items.firstWhere((e) => e.peer.id == '153913802');
      expect(win.isNew, isFalse);
      expect(win.willFillAlias, isFalse);
      expect(win.existingAlias, '家里主力Win');
      expect(win.displayTitle, '家里主力Win');
      expect(win.willAddFav, isTrue);

      final emptyAlias = plan.items.firstWhere((e) => e.peer.id == '222333444');
      expect(emptyAlias.isNew, isFalse);
      expect(emptyAlias.willFillAlias, isTrue);

      final alreadyFav = plan.items.firstWhere((e) => e.peer.id == '555666777');
      expect(alreadyFav.willAddFav, isFalse);

      final mac = plan.items.firstWhere((e) => e.peer.id == '124562959');
      expect(mac.isNew, isTrue);
      expect(mac.willAddFav, isTrue);
      expect(mac.displayTitle, 'M5-Mac');
    });

    test('returns empty plan when clipboard only contains self ID', () {
      final plan = buildPeerImportPlan(
        incoming: const [TransferPeer(id: '999111222', alias: 'Self')],
        existingPeers: const [],
        existingFavIds: const {},
        selfId: '999111222',
      );
      expect(plan.isEmpty, isTrue);
      expect(plan.skippedSelfCount, 1);
    });
  });

  group('buildMobileHomeSections with imported peers', () {
    test('displays imported peers immediately with online overrides and deduplicates against live peers', () {
      final liveRecent = [
        _makePeer('153913802', alias: '', platform: 'Windows', online: false),
      ];
      const imported = [
        TransferPeer(
            id: '153913802', alias: '家里主力Win', platform: 'Windows', fav: false),
        TransferPeer(
            id: '124562959', alias: 'M5-Mac', platform: 'Mac OS', fav: true),
        TransferPeer(
            id: '777888999', alias: 'Android-手机A', platform: 'Android', fav: false),
      ];

      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: const [],
        recentPeers: liveRecent,
        importedPeers: imported,
        onlineOverrides: const {'124562959': true, '777888999': true},
      );

      expect(sections.favorites.length, 1);
      expect(sections.favorites[0].peer.id, '124562959');
      expect(sections.favorites[0].online, isTrue);
      expect(sections.favorites[0].isImportedOnly, isTrue);

      // 153913802 appears once (live peer enriched with imported alias fallback),
      // 777888999 appears as imported-only recent peer with online=true.
      expect(sections.recent.map((e) => e.peer.id).toList(),
          ['153913802', '777888999']);
      expect(sections.recent[0].peer.alias, '家里主力Win');
      expect(sections.recent[0].isImportedOnly, isFalse);
      expect(sections.recent[1].isImportedOnly, isTrue);
      expect(sections.recent[1].online, isTrue);
    });
  });

  group('Export & Import widget flow with result confirmation dialogs', () {
    testWidgets('export button closes sheet and opens Export Result Dialog',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              key: const Key('open_sheet'),
              onPressed: () async {
                final res =
                    await showModalBottomSheet<MobileConnectionSheetResult>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => MobileNewConnectionSheet(
                    initialDraftId: '',
                    forceZh: true,
                    onDraftChanged: (_) {},
                    onConnect: (_) {},
                    onExportPeers: () async => const PeerExportSummary(
                      totalCount: 4,
                      favCount: 2,
                      includedSelfId: '777888999',
                    ),
                  ),
                );
                if (res?.exportSummary != null && context.mounted) {
                  await showDialog<void>(
                    context: context,
                    builder: (_) => MobilePeerExportResultDialog(
                      summary: res!.exportSummary!,
                      forceZh: true,
                    ),
                  );
                }
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(const Key('open_sheet')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('mobile_export_peers_btn')));
      await tester.pumpAndSettle();

      expect(
          find.byKey(const Key('mobile_export_result_dialog')), findsOneWidget);
      expect(find.text('设备列表已复制到剪贴板'), findsOneWidget);
      expect(find.text('4 台设备'), findsOneWidget);
      expect(find.text('777 888 999'), findsOneWidget);

      await tester.tap(find.byKey(const Key('mobile_export_result_ok_btn')));
      await tester.pumpAndSettle();
      expect(
          find.byKey(const Key('mobile_export_result_dialog')), findsNothing);
    });

    testWidgets(
        'import button opens preview, confirms merge, and opens Import Complete Dialog',
        (tester) async {
      var confirmed = false;
      final plan = buildPeerImportPlan(
        incoming: const [
          TransferPeer(id: '153913802', alias: 'Win', fav: true),
          TransferPeer(
              id: '124562959', alias: 'M5-Mac', platform: 'Mac OS', fav: true),
          TransferPeer(id: '999111222', alias: 'Self'),
        ],
        existingPeers: [_makePeer('153913802', alias: '家里主力Win')],
        existingFavIds: const {},
        selfId: '999111222',
      );

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              key: const Key('open_sheet'),
              onPressed: () async {
                final res =
                    await showModalBottomSheet<MobileConnectionSheetResult>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => MobileNewConnectionSheet(
                    initialDraftId: '',
                    forceZh: true,
                    onDraftChanged: (_) {},
                    onConnect: (_) {},
                    onLoadImportFromClipboard: () async => plan,
                    onConfirmImport: (_) async {
                      confirmed = true;
                    },
                  ),
                );
                if (res?.importCompletedPlan != null && context.mounted) {
                  await showDialog<void>(
                    context: context,
                    builder: (_) => MobilePeerImportResultDialog(
                      plan: res!.importCompletedPlan!,
                      forceZh: true,
                    ),
                  );
                }
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(const Key('open_sheet')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('mobile_import_peers_btn')));
      await tester.pumpAndSettle();

      // Import preview visible with preserved alias & self-ID skip notice.
      expect(find.text('确认导入设备'), findsOneWidget);
      expect(find.textContaining('已自动剔除本机 ID'), findsOneWidget);
      expect(find.text('家里主力Win'), findsOneWidget);
      expect(find.text('已存在·保留原别名'), findsOneWidget);
      expect(find.text('+收藏 ★'), findsWidgets);

      await tester.tap(find.byKey(const Key('mobile_import_confirm_btn')));
      await tester.pumpAndSettle();

      expect(confirmed, isTrue);
      expect(
          find.byKey(const Key('mobile_import_result_dialog')), findsOneWidget);
      expect(find.text('导入完成'), findsOneWidget);
      expect(find.text('+1 台'), findsOneWidget);
      expect(find.text('包含：M5-Mac'), findsOneWidget);
      expect(find.text('自动剔除本机 ID'), findsOneWidget);

      await tester.tap(find.byKey(const Key('mobile_import_result_ok_btn')));
      await tester.pumpAndSettle();
      expect(
          find.byKey(const Key('mobile_import_result_dialog')), findsNothing);
    });
  });
}
