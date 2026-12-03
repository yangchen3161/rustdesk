import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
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
    hash: '',
    password: '',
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
  group('buildMobileHomeSections', () {
    test('returns empty sections when all inputs are empty', () {
      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: const [],
        recentPeers: const [],
      );
      expect(sections.isEmpty, isTrue);
      expect(sections.favorites, isEmpty);
      expect(sections.lanDiscovered, isEmpty);
      expect(sections.recent, isEmpty);
      expect(sections.allPeerIds, isEmpty);
    });

    test('deduplicates favorites, LAN, and recent while preserving order and LAN badge', () {
      final favWin = _makePeer('153913802', alias: 'Win', online: false);
      final favMac = _makePeer('124562959', alias: 'M5-Mac', online: true);
      final lanMac = _makePeer('124562959', alias: 'M5-Mac', online: true);
      final lanImac = _makePeer('884210931', alias: 'Studio-iMac', online: true);
      final recentWin = _makePeer('153913802', alias: 'Win', online: true);
      final recentImac = _makePeer('884210931', alias: 'Studio-iMac', online: false);
      final recentUbuntu = _makePeer('289873391', alias: 'Home-Ubuntu', online: true);

      final sections = buildMobileHomeSections(
        favPeers: [favWin, favMac],
        lanPeers: [lanMac, lanImac],
        recentPeers: [recentWin, recentImac, recentUbuntu],
      );

      expect(sections.isEmpty, isFalse);

      // Favorites keep Win & M5-Mac; Win inherits online=true from recentPeers,
      // M5-Mac carries isLan=true without duplicating into lanDiscovered.
      expect(sections.favorites.map((e) => e.peer.id).toList(),
          ['153913802', '124562959']);
      expect(sections.favorites[0].online, isTrue);
      expect(sections.favorites[0].isLan, isFalse);
      expect(sections.favorites[0].sourceTab, PeerTabIndex.fav);
      expect(sections.favorites[1].isLan, isTrue);

      // LAN section excludes M5-Mac (already in favorites), keeps Studio-iMac.
      expect(sections.lanDiscovered.map((e) => e.peer.id).toList(),
          ['884210931']);
      expect(sections.lanDiscovered[0].isFavorite, isFalse);
      expect(sections.lanDiscovered[0].isLan, isTrue);
      expect(sections.lanDiscovered[0].sourceTab, PeerTabIndex.lan);

      // Recent excludes both favorites (Win) and LAN (Studio-iMac), keeps Ubuntu.
      expect(sections.recent.map((e) => e.peer.id).toList(), ['289873391']);
      expect(sections.recent[0].isFavorite, isFalse);
      expect(sections.recent[0].isLan, isFalse);
      expect(sections.recent[0].sourceTab, PeerTabIndex.recent);

      expect(sections.allPeerIds,
          ['153913802', '124562959', '884210931', '289873391']);
    });
  });

  group('MobileHomeSectionsList widget', () {
    Widget wrap(Widget child) {
      return MaterialApp(
        home: Scaffold(body: child),
      );
    }

    testWidgets('hides Favorites and LAN headers completely when empty',
        (tester) async {
      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: const [],
        recentPeers: [
          _makePeer('153913802', alias: 'Win', online: true),
          _makePeer('289873391', alias: 'Home-Ubuntu', online: false),
        ],
      );

      String? tappedId;
      await tester.pumpWidget(wrap(MobileHomeSectionsList(
        sections: sections,
        forceZh: true,
        platformIconBuilder: (_) => const Icon(Icons.computer),
        onTapPeer: (entry) => tappedId = entry.peer.id,
        onToggleFavorite: (_) {},
      )));

      expect(find.byKey(const Key('mobile_home_section_favorites')),
          findsNothing);
      expect(find.text('已收藏'), findsNothing);
      expect(find.byKey(const Key('mobile_home_section_lan')), findsNothing);
      expect(find.text('局域网发现'), findsNothing);
      expect(find.byKey(const Key('mobile_home_section_recent')),
          findsOneWidget);
      expect(find.text('最近连接'), findsOneWidget);

      await tester.tap(find.byKey(const Key('mobile_peer_card_153913802')));
      expect(tappedId, '153913802');
    });

    testWidgets(
        'renders Favorites -> LAN -> Recent in strict vertical order with LAN badge and quick star toggle',
        (tester) async {
      var favIds = <String>{'124562959'};
      final allRecent = [
        _makePeer('124562959', alias: 'M5-Mac', online: true),
        _makePeer('289873391', alias: 'Home-Ubuntu', online: true),
      ];
      final lan = [
        _makePeer('124562959', alias: 'M5-Mac', online: true),
        _makePeer('884210931', alias: 'Studio-iMac', online: true),
      ];

      await tester.pumpWidget(wrap(StatefulBuilder(
        builder: (context, setState) {
          final favPeers =
              allRecent.where((p) => favIds.contains(p.id)).toList();
          final sections = buildMobileHomeSections(
            favPeers: favPeers,
            lanPeers: lan,
            recentPeers: allRecent,
          );
          return MobileHomeSectionsList(
            sections: sections,
            forceZh: true,
            platformIconBuilder: (_) => const Icon(Icons.computer),
            onTapPeer: (_) {},
            onToggleFavorite: (entry) {
              setState(() {
                if (favIds.contains(entry.peer.id)) {
                  favIds.remove(entry.peer.id);
                } else {
                  favIds.add(entry.peer.id);
                }
              });
            },
          );
        },
      )));

      final favY = tester
          .getTopLeft(find.byKey(const Key('mobile_home_section_favorites')))
          .dy;
      final lanY = tester
          .getTopLeft(find.byKey(const Key('mobile_home_section_lan')))
          .dy;
      final recentY = tester
          .getTopLeft(find.byKey(const Key('mobile_home_section_recent')))
          .dy;

      expect(favY, lessThan(lanY));
      expect(lanY, lessThan(recentY));
      expect(
          find.byKey(const Key('mobile_peer_lan_badge_124562959')),
          findsOneWidget);

      // Unstar the only favorite -> Favorites header disappears completely,
      // and M5-Mac moves back into LAN discovery section.
      await tester.tap(find.byKey(const Key('mobile_peer_star_124562959')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('mobile_home_section_favorites')),
          findsNothing);
      expect(find.text('已收藏'), findsNothing);
      expect(find.byKey(const Key('mobile_home_section_lan')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peer_card_124562959')),
          findsOneWidget);
    });

    testWidgets('shows empty state with CTA when no devices exist',
        (tester) async {
      var ctaTapped = false;
      await tester.pumpWidget(wrap(MobileHomeSectionsList(
        sections: const MobileHomeSections(
          favorites: [],
          lanDiscovered: [],
          recent: [],
        ),
        forceZh: true,
        onTapPeer: (_) {},
        onToggleFavorite: (_) {},
        onTapNewConnection: () => ctaTapped = true,
      )));

      expect(find.text('暂无设备'), findsOneWidget);
      await tester
          .tap(find.byKey(const Key('mobile_home_empty_new_connection_btn')));
      expect(ctaTapped, isTrue);
    });
  });

  group('MobileNewConnectionSheet widget', () {
    testWidgets(
        'preserves initial draft ID, clears on ×, and dismisses + connects on submit',
        (tester) async {
      var draft = '153913802';
      String? connectedId;

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              key: const Key('open_sheet'),
              onPressed: () {
                showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => MobileNewConnectionSheet(
                    initialDraftId: draft,
                    forceZh: true,
                    onDraftChanged: (v) => draft = v,
                    onConnect: (id) => connectedId = id,
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ));

      // Open sheet -> retained draft is pre-filled and formatted.
      await tester.tap(find.byKey(const Key('open_sheet')));
      await tester.pumpAndSettle();

      final fieldFinder = find.byKey(const Key('mobile_new_conn_id_field'));
      expect(fieldFinder, findsOneWidget);
      expect(find.text('153 913 802'), findsOneWidget);
      expect(find.textContaining('已保留上次手动输入的 ID'), findsOneWidget);

      // Tap × -> clears text and persists empty draft; submit disabled.
      await tester.tap(find.byKey(const Key('mobile_new_conn_clear_btn')));
      await tester.pumpAndSettle();
      expect(draft, '');
      await tester.tap(find.byKey(const Key('mobile_new_conn_submit_btn')));
      await tester.pumpAndSettle();
      expect(connectedId, isNull);
      expect(fieldFinder, findsOneWidget);

      // Enter a new ID and tap 立即连接 -> saves draft, connects, and dismisses sheet.
      await tester.enterText(fieldFinder, '289873391');
      await tester.pumpAndSettle();
      expect(draft, '289873391');

      await tester.tap(find.byKey(const Key('mobile_new_conn_submit_btn')));
      await tester.pumpAndSettle();

      expect(connectedId, '289873391');
      expect(draft, '289873391');
      expect(fieldFinder, findsNothing);
    });
  });
}
