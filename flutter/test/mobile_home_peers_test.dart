import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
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

    test('blocks LAN discovery by default while deduplicating favorites and recent', () {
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

      // Favorites keep Win & M5-Mac; Win inherits online=true from recentPeers;
      // LAN discovery is completely blocked so isLan is always false.
      expect(sections.favorites.map((e) => e.peer.id).toList(),
          ['153913802', '124562959']);
      expect(sections.favorites[0].online, isTrue);
      expect(sections.favorites[0].isLan, isFalse);
      expect(sections.favorites[0].sourceTab, PeerTabIndex.fav);
      expect(sections.favorites[1].isLan, isFalse);

      // LAN discovery section is always empty on mobile.
      expect(sections.lanDiscovered, isEmpty);

      // Recent excludes favorites (Win), keeps Studio-iMac and Ubuntu without LAN badge.
      expect(sections.recent.map((e) => e.peer.id).toList(),
          ['884210931', '289873391']);
      expect(sections.recent.every((e) => !e.isLan), isTrue);
      expect(sections.recent[0].online, isFalse);
      expect(sections.recent[1].online, isTrue);

      expect(sections.allPeerIds,
          ['153913802', '124562959', '884210931', '289873391']);
    });

    test('computes UU-style 2-tab layout without Recent/LAN, trims online IDs, and filters search/autocomplete', () {
      expect(
        computeMobilePeerTabs(isLoggedIn: true),
        const [
          MobilePeerTabKind.myDevices,
          MobilePeerTabKind.shared,
        ],
      );
      expect(
        computeMobilePeerTabs(isLoggedIn: false),
        const [
          MobilePeerTabKind.myDevices,
          MobilePeerTabKind.shared,
        ],
      );

      final overrides = <String, bool>{};
      expect(
        applyMobileOnlineEvent(
          {'onlines': ' 124 562 959 , 888 ', 'offlines': ' 153 913 802 '},
          overrides,
        ),
        isTrue,
      );
      expect(overrides['124562959'], isTrue);
      expect(overrides['888'], isTrue);
      expect(overrides['153913802'], isFalse);

      final sections = buildMobileHomeSections(
        favPeers: const [],
        recentPeers: [
          _makePeer('124562959', alias: 'Studio Mac', hostname: 'studio-mbp'),
          _makePeer('153913802', alias: 'Office PC', hostname: 'win-box'),
        ],
        onlineOverrides: overrides,
      );
      expect(sections.recent[0].online, isTrue);
      expect(sections.recent[1].online, isFalse);

      expect(
        filterMobilePeerEntries(sections.recent, '124 562')
            .map((e) => e.peer.id)
            .toList(),
        ['124562959'],
      );
      expect(
        filterMobilePeerEntries(sections.recent, 'studio')
            .map((e) => e.peer.id)
            .toList(),
        ['124562959'],
      );
      expect(
        filterMobileAutocompletePeers(
          [
            _makePeer('124562959', alias: 'Studio Mac'),
            _makePeer('124562959', alias: 'Duplicate'),
            _makePeer('153913802', alias: 'Office PC'),
          ],
          '124 562',
        ).map((p) => p.id).toList(),
        ['124562959'],
      );
    });
  });

  group('synced mobile Home peers', () {
    test(
        'converges signed-in devices into 3 tabs while pinning favorites, preserving account metadata, and blocking LAN',
        () {
      final favorite =
          _makePeer('fav', username: '', hostname: '', platform: '');
      final sections = buildMobileHomeSections(
        favPeers: [favorite],
        lanPeers: [
          _makePeer('fav'),
          _makePeer('lan', alias: 'Local label'),
          _makePeer('lan-only', alias: 'Ghost LAN'),
        ],
        recentPeers: [
          for (final id in ['fav', 'lan', 'mine', 'team', 'recent'])
            _makePeer(id),
        ],
        personalAbPeers: [
          _makePeer('mine'),
          _makePeer('lan', alias: 'Account label', online: true),
        ],
        sharedPeers: [
          MobileSharedPeerInput(
            peer: _makePeer('fav', alias: 'Studio', online: true),
            ownerLabel: 'Taylor',
            sharedPassword: 'test-only',
          ),
          MobileSharedPeerInput(peer: _makePeer('team'), ownerLabel: 'First'),
          MobileSharedPeerInput(
              peer: _makePeer('team'),
              ownerLabel: 'Second',
              sharedPassword: 'second-book'),
          MobileSharedPeerInput(peer: _makePeer('team'), ownerLabel: 'Third'),
          MobileSharedPeerInput(peer: _makePeer('mine')),
          MobileSharedPeerInput(
            peer: _makePeer('lan'),
            ownerLabel: 'Morgan',
            sharedPassword: 'test-lan',
          ),
        ],
        groupPeers: [
          _makePeer('own-group')..loginName = 'alex',
          _makePeer('other-group')..loginName = 'sam',
          _makePeer('fav')..loginName = 'sam',
          _makePeer('team', online: true)..loginName = 'sam',
          _makePeer('group-only')
            ..loginName = ' '
            ..device_group_name = ' Operations ',
          _makePeer('unassigned'),
        ],
        currentUserName: 'alex',
        onlineOverrides: const {'own-group': true},
      );
      expect(sections.favorites, isEmpty);
      expect(sections.lanDiscovered, isEmpty);
      // Ghost LAN-only peer is never leaked into any section.
      expect(sections.allPeerIds, [
        'mine',
        'lan',
        'own-group',
        'fav',
        'team',
        'other-group',
        'group-only',
        'recent',
      ]);

      final lan = sections.syncedPersonal[1];
      expect(lan.peer.id, 'lan');
      expect(lan.isSyncedPersonal, isTrue);
      expect(lan.isLan, isFalse);
      expect(lan.isAccountOnly, isFalse);
      expect(lan.sourceTab, PeerTabIndex.recent);
      expect(lan.isShared, isTrue);
      expect(lan.ownerLabel, 'Morgan');
      expect(lan.sharedPassword, 'test-lan');
      expect(lan.peer.alias, 'Account label');
      expect(lan.online, isTrue);
      expect(sections.syncedPersonal.map((e) => e.peer.id),
          ['mine', 'lan', 'own-group']);
      expect(sections.syncedPersonal.last.sourceTab, PeerTabIndex.group);
      expect(sections.syncedPersonal.last.online, isTrue);

      final pinnedShared = sections.shared.first;
      expect(pinnedShared.peer.id, 'fav');
      expect(pinnedShared.isFavorite, isTrue);
      expect(pinnedShared.isLan, isFalse);
      expect(pinnedShared.isShared, isTrue);
      expect(pinnedShared.isAccountOnly, isFalse);
      expect(pinnedShared.ownerLabel, 'Taylor');
      expect(pinnedShared.sharedPassword, 'test-only');
      expect(pinnedShared.online, isTrue);
      expect(pinnedShared.peer.alias, 'Studio');
      expect(pinnedShared.peer.username, 'user');
      expect(pinnedShared.peer.hostname, 'host');
      expect(pinnedShared.peer.platform, 'Windows');
      expect(favorite.alias, isEmpty);

      expect(sections.shared.map((e) => e.peer.id),
          ['fav', 'team', 'other-group', 'group-only']);
      expect(sections.shared[1].ownerLabel, 'Second');
      expect(sections.shared[1].sharedPassword, 'second-book');
      expect(sections.shared[1].isAccountOnly, isFalse);
      expect(sections.shared[1].sourceTab, PeerTabIndex.recent);
      expect(sections.shared.last.isAccountOnly, isTrue);
      expect(sections.shared[1].online, isTrue);
      expect(sections.shared[2].ownerLabel, 'sam');
      expect(sections.shared.last.ownerLabel, 'Operations');
      expect(sections.shared.last.sharedPassword, isEmpty);
      expect(sections.recent.single.peer.id, 'recent');
    });

    test('favorites an account device in-place before its first connection',
        () {
      MobileHomeSections build(List<String> favorites) =>
          buildMobileHomeSections(
            favPeers: const [],
            lanPeers: const [],
            recentPeers: const [],
            sharedPeers: [
              MobileSharedPeerInput(
                peer: _makePeer('shared'),
                ownerLabel: 'Team',
                sharedPassword: 'test-only',
              ),
            ],
            accountFavoriteIds: favorites,
          );
      final pinned = build(['shared', 'stale']);
      expect(pinned.allPeerIds, ['shared']);
      expect(pinned.favorites, isEmpty);
      expect(pinned.shared.single.isFavorite, isTrue);
      expect(pinned.shared.single.isAccountOnly, isTrue);
      expect(pinned.shared.single.sharedPassword, 'test-only');
      final unpinned = build([]);
      expect(unpinned.isEmpty, isFalse);
      expect(unpinned.favorites, isEmpty);
      expect(unpinned.shared.single.isFavorite, isFalse);
      expect(unpinned.shared.single.ownerLabel, 'Team');
    });
  });

  group('MobileHomeSectionsList widget', () {
    Widget wrap(Widget child) {
      return MaterialApp(
        home: Scaffold(body: child),
      );
    }

    testWidgets('shows My Devices & Shared tabs without Recent/LAN/search/refresh when logged out',
        (tester) async {
      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: [_makePeer('884210931', alias: 'Ghost-LAN', online: true)],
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

      expect(find.byKey(const Key('mobile_peers_segmented_bar')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_shared')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_indicator_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_indicator_shared')), findsNothing);
      expect(find.byKey(const Key('mobile_peers_search_btn')), findsNothing);
      expect(find.byKey(const Key('mobile_peers_refresh_btn')), findsNothing);
      expect(find.text('我的设备'), findsOneWidget);
      expect(find.text('共享设备'), findsOneWidget);
      expect(find.text('最近'), findsNothing);
      expect(find.text('局域网'), findsNothing);
      expect(find.text('局域网发现'), findsNothing);
      expect(find.byKey(const Key('mobile_peer_card_884210931')), findsNothing);

      // Verify compact Plan A horizontal card height (64..104px) and tap-to-connect.
      final cardHeight =
          tester.getSize(find.byKey(const Key('mobile_peer_card_153913802'))).height;
      expect(cardHeight, greaterThanOrEqualTo(64));
      expect(cardHeight, lessThan(105));

      await tester.tap(find.byKey(const Key('mobile_peer_card_153913802')));
      expect(tappedId, '153913802');
    });

    testWidgets(
        'pins favorites above recent inside Recent tab with quick star toggle and zero LAN badges',
        (tester) async {
      var favIds = <String>{'124562959'};
      final allRecent = [
        _makePeer('289873391', alias: 'Home-Ubuntu', online: true),
        _makePeer('124562959', alias: 'M5-Mac', online: true),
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

      final macY = tester
          .getTopLeft(find.byKey(const Key('mobile_peer_card_124562959')))
          .dy;
      final ubuntuY = tester
          .getTopLeft(find.byKey(const Key('mobile_peer_card_289873391')))
          .dy;

      // Favorited M5-Mac is pinned above Home-Ubuntu; LAN-only Studio-iMac is blocked.
      expect(macY, lessThan(ubuntuY));
      expect(find.byKey(const Key('mobile_peer_lan_badge_124562959')),
          findsNothing);
      expect(find.byKey(const Key('mobile_peer_card_884210931')), findsNothing);

      // Unstar M5-Mac -> moves back into natural order below Home-Ubuntu.
      await tester.tap(find.byKey(const Key('mobile_peer_star_124562959')));
      await tester.pumpAndSettle();

      final macAfterY = tester
          .getTopLeft(find.byKey(const Key('mobile_peer_card_124562959')))
          .dy;
      final ubuntuAfterY = tester
          .getTopLeft(find.byKey(const Key('mobile_peer_card_289873391')))
          .dy;
      expect(ubuntuAfterY, lessThan(macAfterY));
    });

    testWidgets(
        'renders only My Devices & Shared tabs, highlights strictly one active tab on switch (light & dark), and omits search/refresh/Recent',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const owner = 'A team with a long display name';
      Future<void> show({
        required bool signedIn,
        required bool zh,
        Brightness brightness = Brightness.light,
      }) async {
        final sections = buildMobileHomeSections(
          favPeers: [_makePeer('pin', alias: 'A very long local device name')],
          lanPeers: [_makePeer('pin'), _makePeer('lan')],
          recentPeers: [_makePeer('recent', alias: 'Recent Box')],
          personalAbPeers: signedIn ? [_makePeer('mine', alias: 'My Mac', online: true)] : const [],
          sharedPeers: signedIn
              ? [
                  MobileSharedPeerInput(peer: _makePeer('pin', online: true), ownerLabel: owner),
                  MobileSharedPeerInput(peer: _makePeer('shared'), ownerLabel: 'Studio'),
                ]
              : const [],
        );
        await tester.pumpWidget(MaterialApp(
          theme: brightness == Brightness.dark ? ThemeData.dark() : ThemeData.light(),
          home: Scaffold(
            body: MobileHomeSectionsList(
              sections: sections,
              isSignedIn: signedIn,
              forceZh: zh,
              platformIconBuilder: (_) => const Icon(Icons.computer),
              onTapPeer: (_) {},
              onToggleFavorite: (_) {},
              onOpenMenu: (_, __) {},
            ),
          ),
        ));
      }

      await show(signedIn: true, zh: true);
      expect(find.byKey(const Key('mobile_peers_tab_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_shared')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_search_btn')), findsNothing);
      expect(find.byKey(const Key('mobile_peers_refresh_btn')), findsNothing);
      expect(find.text('我的设备'), findsOneWidget);
      expect(find.text('共享设备'), findsOneWidget);
      expect(find.text('最近'), findsNothing);
      expect(find.text('局域网'), findsNothing);
      // Strictly only My Devices tab indicator is lit initially.
      expect(find.byKey(const Key('mobile_peers_tab_indicator_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_indicator_shared')), findsNothing);
      // Defaults to 我的设备.
      expect(find.byKey(const Key('mobile_peer_card_mine')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peer_card_shared')), findsNothing);
      expect(find.byKey(const Key('mobile_peer_card_lan')), findsNothing);
      expect(find.byKey(const Key('mobile_peer_card_recent')), findsNothing);

      // Switch to 共享设备 tab: indicator moves exclusively (never both lit).
      await tester.tap(find.byKey(const Key('mobile_peers_tab_shared')));
      await tester.pump();
      expect(find.byKey(const Key('mobile_peers_tab_indicator_myDevices')), findsNothing);
      expect(find.byKey(const Key('mobile_peers_tab_indicator_shared')), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mobile_peer_card_pin')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peer_card_shared')), findsOneWidget);
      expect(find.text('来自 $owner'), findsOneWidget);
      expect(find.text('来自 Studio'), findsOneWidget);
      expect(find.byKey(const Key('mobile_peer_shared_badge_pin')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peer_lan_badge_pin')), findsNothing);
      expect(tester.takeException(), isNull);

      // Verify Dark Mode tab switching also lights strictly one tab at a time.
      await show(signedIn: true, zh: true, brightness: Brightness.dark);
      await tester.tap(find.byKey(const Key('mobile_peers_tab_myDevices')));
      await tester.pump();
      expect(find.byKey(const Key('mobile_peers_tab_indicator_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_indicator_shared')), findsNothing);
      expect(tester.takeException(), isNull);

      await show(signedIn: true, zh: false);
      expect(find.text('My Devices'), findsOneWidget);
      expect(find.text('Shared'), findsOneWidget);
      expect(find.text('Recent'), findsNothing);

      await show(signedIn: false, zh: false);
      expect(find.byKey(const Key('mobile_peers_tab_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_shared')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peer_card_shared')), findsNothing);
      expect(find.byKey(const Key('mobile_peer_card_mine')), findsNothing);
      expect(find.byKey(const Key('mobile_peer_card_lan')), findsNothing);
      expect(find.byKey(const Key('mobile_peer_card_pin')), findsOneWidget);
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

    testWidgets(
        'shows autocomplete suggestions from known peers and connects on tap',
        (tester) async {
      String? connectedId;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              key: const Key('open_sheet_ac'),
              onPressed: () {
                showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => MobileNewConnectionSheet(
                    initialDraftId: '',
                    knownPeers: [
                      _makePeer('124562959', alias: 'Studio Mac'),
                      _makePeer('289873391', alias: 'Office PC'),
                    ],
                    forceZh: true,
                    onDraftChanged: (_) {},
                    onConnect: (id) => connectedId = id,
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(const Key('open_sheet_ac')));
      await tester.pumpAndSettle();

      await tester.enterText(
          find.byKey(const Key('mobile_new_conn_id_field')), '1245');
      await tester.pumpAndSettle();

      expect(
          find.byKey(const Key('mobile_new_conn_autocomplete_list')), findsOneWidget);
      expect(find.byKey(const Key('mobile_new_conn_suggestion_124562959')),
          findsOneWidget);
      expect(find.byKey(const Key('mobile_new_conn_suggestion_289873391')),
          findsNothing);

      await tester.tap(
          find.byKey(const Key('mobile_new_conn_suggestion_124562959')));
      await tester.pumpAndSettle();
      expect(connectedId, '124562959');
    });

    testWidgets(
        'uncontrolled MobileHomeSectionsList resets active tab to My Devices when transitioning from signed out to signed in',
        (tester) async {
      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: const [],
        recentPeers: [_makePeer('200001', alias: 'Recent Laptop')],
        personalAbPeers: [_makePeer('100001', alias: 'My Work Mac')],
      );

      Future<void> pumpState({required bool signedIn}) async {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: MobileHomeSectionsList(
              sections: sections,
              isSignedIn: signedIn,
              forceZh: true,
              platformIconBuilder: (_) => const Icon(Icons.laptop_mac),
              onTapPeer: (_) {},
              onToggleFavorite: (_) {},
            ),
          ),
        ));
        await tester.pumpAndSettle();
      }

      // Signed out: tap Shared explicitly (persists _internalActiveTab = shared).
      await pumpState(signedIn: false);
      await tester.tap(find.byKey(const Key('mobile_peers_tab_shared')));
      await tester.pumpAndSettle();
      expect(find.text('暂无共享设备'), findsOneWidget);

      // Sign in: must reset active tab to My Devices rather than staying on Shared.
      await pumpState(signedIn: true);
      expect(find.byKey(const Key('mobile_peers_tab_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_indicator_myDevices')), findsOneWidget);
      expect(find.byKey(const Key('mobile_peers_tab_indicator_shared')), findsNothing);
      expect(find.text('My Work Mac'), findsOneWidget);
      expect(find.text('Recent Laptop'), findsNothing);
    });
  });

  group('cold-start loading gate and desktop thumbnail preview cards', () {
    test('computeMobileHomePeersLoading prevents cold-start empty-device flash without infinite spin', () {
      // 1. Cached peers already available on Frame 1 -> never spin.
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: true,
          hasAccessToken: true,
          hasSessionError: false,
          isCloudTab: true,
          tabEmpty: false,
          hasSyncedSession: false,
          accountSyncInFlight: true,
          accountSyncAttempted: false,
          modelLoading: true,
          localPeersLoaded: false,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
        ),
        isFalse,
      );

      // 2. Cold start restoring saved access_token before userName arrives -> loading.
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: false,
          hasAccessToken: true,
          hasSessionError: false,
          isCloudTab: false,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: false,
          accountSyncAttempted: false,
          modelLoading: false,
          localPeersLoaded: false,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
        ),
        isTrue,
      );

      // 3. Logged-in cloud tab before initial sync settles (even when modelLoading==false
      //    during list fetch or bind.mainGetFav gap) -> loading (prevents 暂无云端设备 flash).
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: true,
          hasAccessToken: true,
          hasSessionError: false,
          isCloudTab: true,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: false,
          accountSyncAttempted: false,
          modelLoading: false,
          localPeersLoaded: true,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
        ),
        isTrue,
      );
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: true,
          hasAccessToken: true,
          hasSessionError: false,
          isCloudTab: true,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: true,
          accountSyncAttempted: false,
          modelLoading: false,
          localPeersLoaded: true,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.shared,
        ),
        isTrue,
      );

      // 4. Sync settled cleanly with 0 devices -> stops loading and allows empty state.
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: true,
          hasAccessToken: true,
          hasSessionError: false,
          isCloudTab: true,
          tabEmpty: true,
          hasSyncedSession: true,
          accountSyncInFlight: false,
          accountSyncAttempted: true,
          modelLoading: false,
          localPeersLoaded: true,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
        ),
        isFalse,
      );

      // 5. Sync failed / network error -> stops loading so error retry state renders.
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: true,
          hasAccessToken: true,
          hasSessionError: true,
          isCloudTab: true,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: false,
          accountSyncAttempted: true,
          modelLoading: false,
          localPeersLoaded: true,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
        ),
        isFalse,
      );

      // 6. Signed-out cold start waits for local fav/recent FFI load on My Devices,
      //    but shows sign-in guidance immediately on Shared tab.
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: false,
          hasAccessToken: false,
          hasSessionError: false,
          isCloudTab: false,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: false,
          accountSyncAttempted: false,
          modelLoading: false,
          localPeersLoaded: false,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
        ),
        isTrue,
      );
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: false,
          hasAccessToken: false,
          hasSessionError: false,
          isCloudTab: false,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: false,
          accountSyncAttempted: false,
          modelLoading: false,
          localPeersLoaded: true,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
        ),
        isFalse,
      );
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: false,
          hasAccessToken: false,
          hasSessionError: false,
          isCloudTab: false,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: false,
          accountSyncAttempted: false,
          modelLoading: false,
          localPeersLoaded: false,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.shared,
        ),
        isFalse,
      );

      // 7. Logged-in state without a sessionKey (empty access_token) must not spin infinitely.
      expect(
        computeMobileHomePeersLoading(
          isLoggedIn: true,
          hasAccessToken: false,
          hasSessionError: false,
          isCloudTab: true,
          tabEmpty: true,
          hasSyncedSession: false,
          accountSyncInFlight: false,
          accountSyncAttempted: false,
          modelLoading: false,
          localPeersLoaded: true,
          cloudPanelsEnabled: true,
          activeTab: MobilePeerTabKind.myDevices,
          hasSessionKey: false,
        ),
        isFalse,
      );
    });

    testWidgets(
        'renders cached desktop thumbnail and placeholder cleanly on 320px cards in light & dark themes',
        (tester) async {
      late Directory tempDir;
      late KapiPeerThumbnailStore store;
      final saved = await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('kapi_card_thumb_');
        store = KapiPeerThumbnailStore.forTesting(tempDir);
        final rgba = Uint8List(64 * 36 * 4);
        for (var i = 0; i < rgba.length; i += 4) {
          rgba[i] = 60;
          rgba[i + 1] = 130;
          rgba[i + 2] = 220;
          rgba[i + 3] = 255;
        }
        return store.saveRgba(
          peerId: '100001',
          rgba: rgba,
          width: 64,
          height: 36,
          runInIsolate: false,
        );
      });
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });
      expect(saved, isTrue);

      final withThumb = _makePeer('100001', alias: 'Studio MacBook Pro', platform: 'Mac OS', online: true);
      final withoutThumb = _makePeer('100002', alias: 'Office Windows PC', platform: 'Windows', online: false);
      final sections = buildMobileHomeSections(
        favPeers: const [],
        recentPeers: const [],
        personalAbPeers: [withThumb, withoutThumb],
      );

      final fixedNow = store.thumbnailFor('100001')!.updatedAt.add(const Duration(minutes: 5));

      for (final brightness in [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: MediaQuery(
            data: const MediaQueryData(size: Size(320, 720)),
            child: Scaffold(
              body: MobileHomeSectionsList(
                sections: sections,
                isSignedIn: true,
                forceZh: true,
                platformIconBuilder: (_) => const Icon(Icons.laptop_mac, size: 18),
                thumbnailLookup: store.thumbnailFor,
                nowForThumbnailAge: fixedNow,
                onTapPeer: (_) {},
                onToggleFavorite: (_) {},
                onOpenMenu: (_, __) {},
              ),
            ),
          ),
        ));
        await tester.pump();

        expect(find.byKey(const Key('mobile_peer_thumbnail_100001')), findsOneWidget);
        expect(find.byKey(const Key('mobile_peer_thumb_age_100001')), findsOneWidget);
        expect(find.text('5分钟前'), findsOneWidget);
        expect(find.byKey(const Key('mobile_peer_thumbnail_placeholder_100002')), findsOneWidget);
        expect(find.text('离线'), findsOneWidget);
        // Must remain a single unified list without split Favorites / All section headers.
        expect(find.textContaining('置顶收藏'), findsNothing);
        expect(find.textContaining('全部设备'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });

    test('removeMobileHomePeer invokes removeThumbnail cleanup', () async {
      final deletedThumbs = <String>[];
      final entry = MobileHomePeerEntry(
        peer: _makePeer('153913802', alias: 'Old PC'),
        isFavorite: false,
        isLan: false,
        online: false,
        sourceTab: PeerTabIndex.recent,
      );
      await removeMobileHomePeer(
        entry: entry,
        getFavs: () async => const [],
        storeFavs: (_) async {},
        loadFavPeers: () {},
        setImportedFav: (_, __) async {},
        removeImportedPeer: (_) async {},
        removeLocalPeer: (_) async {},
        loadRecentPeers: () {},
        removeDiscoveredPeer: (_) async {},
        loadLanPeers: () {},
        removeThumbnail: (id) async => deletedThumbs.add(id),
      );
      expect(deletedThumbs, ['153913802']);
    });

    testWidgets(
        'shows only a single resolved device name on cards without user@host or client ID',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final named = _makePeer(
        '124562959',
        alias: 'M4 Max MacBook Pro',
        username: 'miyongpeng',
        hostname: 'Studio-MBP',
        platform: 'Mac OS',
        online: true,
      );
      final hostOnly = _makePeer(
        '153913802',
        alias: '',
        username: 'dev',
        hostname: 'WIN11-BUILD-01',
        platform: 'Windows',
        online: true,
      );
      final idOnly = _makePeer(
        '884210931',
        alias: '',
        username: '',
        hostname: '',
        platform: 'Linux',
        online: false,
      );

      expect(resolveMobilePeerDisplayName(named), 'M4 Max MacBook Pro');
      expect(resolveMobilePeerDisplayName(hostOnly), 'WIN11-BUILD-01');
      expect(resolveMobilePeerDisplayName(idOnly), '884 210 931');

      final sections = buildMobileHomeSections(
        favPeers: const [],
        recentPeers: const [],
        personalAbPeers: [named, hostOnly, idOnly],
      );

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: MobileHomeSectionsList(
            sections: sections,
            isSignedIn: true,
            forceZh: true,
            platformIconBuilder: (_) => const Icon(Icons.laptop_mac, size: 18),
            onTapPeer: (_) {},
            onToggleFavorite: (_) {},
            onOpenMenu: (_, __) {},
          ),
        ),
      ));
      await tester.pump();

      expect(find.text('M4 Max MacBook Pro'), findsOneWidget);
      expect(find.text('WIN11-BUILD-01'), findsOneWidget);
      expect(find.text('884 210 931'), findsOneWidget);
      // Never show redundant username@hostname or duplicate 9-digit IDs on cards.
      expect(find.text('miyongpeng@Studio-MBP'), findsNothing);
      expect(find.text('dev@WIN11-BUILD-01'), findsNothing);
      expect(find.text('124 562 959'), findsNothing);
      expect(find.text('153 913 802'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('drag-to-reorder with favorites always pinned on top', () {
    MobileHomePeerEntry mkEntry(String id, {required bool fav, String alias = ''}) {
      return MobileHomePeerEntry(
        peer: _makePeer(id, alias: alias.isEmpty ? 'Dev-$id' : alias, online: true),
        isFavorite: fav,
        isLan: false,
        online: true,
        sourceTab: PeerTabIndex.ab,
      );
    }

    test('applyMobilePeerCustomOrder preserves custom order within each zone and always keeps favorites above non-favorites', () {
      final raw = [
        mkEntry('fav1', fav: true),
        mkEntry('fav2', fav: true),
        mkEntry('fav3', fav: true),
        mkEntry('non1', fav: false),
        mkEntry('non2', fav: false),
        mkEntry('non3', fav: false),
      ];
      // Even if savedOrderIds lists non2 first, favorites MUST stay pinned above all non-favorites.
      final ordered = applyMobilePeerCustomOrder(
        raw,
        const ['non2', 'fav3', 'fav1', 'non3', 'non1'],
      );
      expect(
        ordered.map((e) => e.peer.id).toList(),
        ['fav3', 'fav1', 'fav2', 'non2', 'non3', 'non1'],
      );
    });

    test('reorderMobilePeerListWithinFavoritePartition allows in-zone drags and strictly clamps cross-boundary drags', () {
      final list = [
        mkEntry('100001', fav: true),
        mkEntry('100002', fav: true),
        mkEntry('200001', fav: false),
        mkEntry('200002', fav: false),
        mkEntry('200003', fav: false),
      ];

      // 1. Reorder inside favorites: move fav0 -> after fav1 (newIndex=2).
      final favMove = reorderMobilePeerListWithinFavoritePartition(
        entries: list,
        oldIndex: 0,
        newIndex: 2,
      );
      expect(favMove.clampedByFavoriteBoundary, isFalse);
      expect(favMove.updatedOrderIds, ['100002', '100001', '200001', '200002', '200003']);

      // 2. Reorder inside non-favorites: move non2 (idx 4) -> before non0 (newIndex=2).
      final nonMove = reorderMobilePeerListWithinFavoritePartition(
        entries: list,
        oldIndex: 4,
        newIndex: 2,
      );
      expect(nonMove.clampedByFavoriteBoundary, isFalse);
      expect(nonMove.updatedOrderIds, ['100001', '100002', '200003', '200001', '200002']);

      // 3. Cross-boundary: drag non2 (idx 4) up to top (newIndex=0) -> clamped to index 2 (below favs!).
      final nonToTop = reorderMobilePeerListWithinFavoritePartition(
        entries: list,
        oldIndex: 4,
        newIndex: 0,
        previousSavedOrderIds: const ['999999'],
      );
      expect(nonToTop.clampedByFavoriteBoundary, isTrue);
      expect(
        nonToTop.updatedOrderIds,
        ['100001', '100002', '200003', '200001', '200002', '999999'],
      );

      // 4. Cross-boundary no-op: drag first non-fav (idx 2) up to index 0 -> clamped back to 2 (null).
      final blockedUp = reorderMobilePeerListWithinFavoritePartition(
        entries: list,
        oldIndex: 2,
        newIndex: 0,
      );
      expect(blockedUp.clampedByFavoriteBoundary, isTrue);
      expect(blockedUp.updatedOrderIds, isNull);

      // 5. Cross-boundary: drag first fav (idx 0) all the way to bottom (newIndex=5) -> clamped to idx 1.
      final favToBottom = reorderMobilePeerListWithinFavoritePartition(
        entries: list,
        oldIndex: 0,
        newIndex: 5,
      );
      expect(favToBottom.clampedByFavoriteBoundary, isTrue);
      expect(favToBottom.updatedOrderIds, ['100002', '100001', '200001', '200002', '200003']);

      // 6. Cross-boundary no-op: drag last fav (idx 1) to bottom (newIndex=5) -> stays idx 1 (null).
      final blockedDown = reorderMobilePeerListWithinFavoritePartition(
        entries: list,
        oldIndex: 1,
        newIndex: 5,
      );
      expect(blockedDown.clampedByFavoriteBoundary, isTrue);
      expect(blockedDown.updatedOrderIds, isNull);
    });

    test('MobilePeerOrderStore encodes, decodes, caps scopes, and handles corrupted input safely', () {
      expect(MobilePeerOrderStore.decodeAll(''), isEmpty);
      expect(MobilePeerOrderStore.decodeAll('{invalid'), isEmpty);
      // Non-string items in JSON array must be ignored rather than coerced to "null"/"true".
      final nonStringDecoded = MobilePeerOrderStore.decodeAll(
        '{"v":1,"scopes":{"local":{"myDevices":[null,true,{},123," 124 562 959 "]}}}',
      );
      expect(nonStringDecoded['local']?[MobilePeerTabKind.myDevices], ['124562959']);

      final encoded = MobilePeerOrderStore.encodeAll({
        for (var i = 0; i < 10; i++)
          'u:user$i': {
            MobilePeerTabKind.myDevices: [' 124 562 959 ', '153913802', '124562959'],
            MobilePeerTabKind.shared: ['900112233'],
          },
      });
      final decoded = MobilePeerOrderStore.decodeAll(encoded);
      // Capped to latest maxScopes (8): user0 & user1 dropped, user2..user9 retained.
      expect(decoded.length, MobilePeerOrderStore.maxScopes);
      expect(decoded.containsKey('u:user0'), isFalse);
      expect(decoded['u:user9']?[MobilePeerTabKind.myDevices], ['124562959', '153913802']);
      expect(decoded['u:user9']?[MobilePeerTabKind.shared], ['900112233']);
    });

    testWidgets('MobileHomeSectionsList reorders within a single flat list and keeps favorites pinned above non-favorites', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final sections = buildMobileHomeSections(
        favPeers: const [],
        recentPeers: const [],
        personalAbPeers: [
          _makePeer('100001', alias: 'Fav A', online: true),
          _makePeer('100002', alias: 'Fav B', online: true),
          _makePeer('200001', alias: 'Normal 1', online: true),
          _makePeer('200002', alias: 'Normal 2', online: true),
        ],
        accountFavoriteIds: const ['100001', '100002'],
      );

      var orderByTab = <MobilePeerTabKind, List<String>>{};
      var blockedCount = 0;

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => MobileHomeSectionsList(
              sections: sections,
              isSignedIn: true,
              forceZh: true,
              platformIconBuilder: (_) => const Icon(Icons.laptop_mac, size: 16),
              customOrderByTab: orderByTab,
              onReorderPeers: (tab, nextOrder) {
                setState(() => orderByTab = {...orderByTab, tab: nextOrder});
              },
              onReorderBlockedByFavorites: () => blockedCount++,
              onTapPeer: (_) {},
              onToggleFavorite: (_) {},
              onOpenMenu: (_, __) {},
            ),
          ),
        ),
      ));
      await tester.pump();

      // Flat unified list: zero section headers!
      expect(find.textContaining('置顶收藏'), findsNothing);
      expect(find.textContaining('全部设备'), findsNothing);

      final reorderable = tester.widget<ReorderableListView>(
        find.byKey(const Key('mobile_peers_reorderable_list_myDevices')),
      );

      // Drag Normal 2 (index 3) up to index 0 (above favorites) -> clamped to index 2 (still below Fav A & Fav B!).
      final ReorderCallback? onReorder1 = reorderable.onReorder;
      onReorder1!(3, 0);
      await tester.pumpAndSettle();

      expect(blockedCount, 1);
      expect(orderByTab[MobilePeerTabKind.myDevices], ['100001', '100002', '200002', '200001']);

      final favAY = tester.getTopLeft(find.byKey(const Key('mobile_peer_card_100001'))).dy;
      final favBY = tester.getTopLeft(find.byKey(const Key('mobile_peer_card_100002'))).dy;
      final n2Y = tester.getTopLeft(find.byKey(const Key('mobile_peer_card_200002'))).dy;
      final n1Y = tester.getTopLeft(find.byKey(const Key('mobile_peer_card_200001'))).dy;
      expect(favAY, lessThan(favBY));
      expect(favBY, lessThan(n2Y));
      expect(n2Y, lessThan(n1Y));

      // Drag Fav A (index 0) down to index 4 (bottom) -> clamped to index 1 (below Fav B, still above Normal 2!).
      final reorderable2 = tester.widget<ReorderableListView>(
        find.byKey(const Key('mobile_peers_reorderable_list_myDevices')),
      );
      final ReorderCallback? onReorder2 = reorderable2.onReorder;
      onReorder2!(0, 4);
      await tester.pumpAndSettle();

      expect(blockedCount, 2);
      expect(orderByTab[MobilePeerTabKind.myDevices], ['100002', '100001', '200002', '200001']);

      final favB2Y = tester.getTopLeft(find.byKey(const Key('mobile_peer_card_100002'))).dy;
      final favA2Y = tester.getTopLeft(find.byKey(const Key('mobile_peer_card_100001'))).dy;
      final n2AfterY = tester.getTopLeft(find.byKey(const Key('mobile_peer_card_200002'))).dy;
      expect(favB2Y, lessThan(favA2Y));
      expect(favA2Y, lessThan(n2AfterY));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'compact Plan A cards have zero RenderFlex overflow at 320px across M2/M3 and EN/ZH and ... menu ignores long-press drags',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final ownedWithThumb = _makePeer('100001', alias: 'M4 Max MacBook Pro', online: true)
        ..ownedByMe = true;
      final offlineSharedPw = _makePeer('200001', alias: 'Shared Build Server', online: false)
        ..passwordlessScope = 'shared';
      final sections = buildMobileHomeSections(
        favPeers: const [],
        recentPeers: const [],
        personalAbPeers: [ownedWithThumb],
        sharedPeers: [
          MobileSharedPeerInput(
            peer: offlineSharedPw,
            ownerLabel: 'A very long colleague display name',
          ),
        ],
      );

      final now = DateTime.now();
      final fakeThumb = KapiPeerThumbnailMeta(
        peerKey: '100001',
        filePath: '/nonexistent/path/thumb.jpg',
        updatedAt: now.subtract(const Duration(minutes: 59)),
        version: 1,
      );

      for (final useM3 in [false, true]) {
        for (final isZh in [false, true]) {
          for (final tab in [MobilePeerTabKind.myDevices, MobilePeerTabKind.shared]) {
            var menuOpened = 0;
            await tester.pumpWidget(MaterialApp(
              theme: ThemeData(useMaterial3: useM3),
              home: Scaffold(
                body: MobileHomeSectionsList(
                  sections: sections,
                  isSignedIn: true,
                  activeTab: tab,
                  forceZh: isZh,
                  platformIconBuilder: (_) => const Icon(Icons.laptop_mac, size: 16),
                  thumbnailLookup: (id) => id == '100001' ? fakeThumb : null,
                  nowForThumbnailAge: now,
                  onTapPeer: (_) {},
                  onToggleFavorite: (_) {},
                  onOpenMenu: (_, __) => menuOpened++,
                ),
              ),
            ));
            await tester.pump();
            expect(tester.takeException(), isNull,
                reason: 'Overflow at 320px (useM3=$useM3, isZh=$isZh, tab=$tab)');

            // Verify menu button does NOT fire prematurely on pointer-down (before release).
            if (tab == MobilePeerTabKind.myDevices) {
              final menuBtn = find.byKey(const Key('mobile_peer_menu_btn_100001'));
              final gesture = await tester.startGesture(tester.getCenter(menuBtn));
              await tester.pump(const Duration(milliseconds: 150));
              expect(menuOpened, 0);
              await gesture.moveBy(const Offset(0, 60));
              await tester.pump();
              await gesture.up();
              await tester.pump();
              expect(menuOpened, 0);

              // Normal tap DOES open menu cleanly.
              await tester.tap(menuBtn);
              await tester.pump();
              expect(menuOpened, 1);
            }
          }
        }
      }
    });
  });
}
