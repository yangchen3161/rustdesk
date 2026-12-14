import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/pages/mobile_keyboard_shortcuts_page.dart';
import 'package:flutter_hbb/mobile/pages/settings_page.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:settings_ui/settings_ui.dart';

Peer _peer(
  String id, {
  String alias = 'Office Mac',
  String platform = 'macOS',
  bool online = true,
  String hash = '',
}) {
  final p = Peer(
    id: id,
    hash: hash,
    password: '',
    username: 'user',
    hostname: 'host',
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
  p.online = online;
  return p;
}

void main() {
  group('Unified Mobile Peer Card Menu (aligned with macOS)', () {
    test('builds exact 3-item minimal menu without removed Favorite toggle across local, fav, LAN, personal, shared, imported peers',
        () {
      final entries = <MobileHomePeerEntry>[
        MobileHomePeerEntry(
          peer: _peer('100001'),
          isFavorite: false,
          isLan: false,
          online: true,
          sourceTab: PeerTabIndex.recent,
        ),
        MobileHomePeerEntry(
          peer: _peer('100002'),
          isFavorite: true,
          isLan: false,
          online: true,
          sourceTab: PeerTabIndex.fav,
        ),
        MobileHomePeerEntry(
          peer: _peer('100003'),
          isFavorite: false,
          isLan: true,
          online: true,
          sourceTab: PeerTabIndex.lan,
        ),
        MobileHomePeerEntry(
          peer: _peer('100004'),
          isFavorite: false,
          isLan: false,
          online: true,
          sourceTab: PeerTabIndex.ab,
          isSyncedPersonal: true,
        ),
        MobileHomePeerEntry(
          peer: _peer('100005'),
          isFavorite: false,
          isLan: false,
          online: true,
          sourceTab: PeerTabIndex.ab,
          isShared: true,
          ownerLabel: 'Team',
        ),
        MobileHomePeerEntry(
          peer: _peer('100006'),
          isFavorite: false,
          isLan: false,
          online: false,
          sourceTab: PeerTabIndex.recent,
          isImportedOnly: true,
        ),
      ];

      for (final entry in entries) {
        final specs = buildMobilePeerMenuSpecs(
          entry: entry,
          isZh: true,
          canAddToMyDevices: false,
          hasSavedPassword: false,
        );
        expect(
          specs.map((s) => s.action).toList(),
          const [
            MobilePeerMenuAction.fileTransfer,
            MobilePeerMenuAction.rename,
            MobilePeerMenuAction.remove,
          ],
        );
        expect(specs[0].label, '传输文件');
        expect(specs[1].label, '重命名');
        expect(specs[2].label, '移除');
        expect(specs[2].isDestructive, isTrue);
        expect(specs[2].dividerBefore, isTrue);
      }
    });

    test('uses 保存到我的设备 when logged in and not in personal AB, and shows 忘记密码 only above 移除 when saved',
        () {
      final entry = MobileHomePeerEntry(
        peer: _peer('200001', hash: 'saved-hash'),
        isFavorite: false,
        isLan: false,
        online: true,
        sourceTab: PeerTabIndex.recent,
      );

      final withSavedPassword = buildMobilePeerMenuSpecs(
        entry: entry,
        isZh: true,
        canAddToMyDevices: true,
        hasSavedPassword: true,
      );
      expect(
        withSavedPassword.map((s) => s.action).toList(),
        const [
          MobilePeerMenuAction.fileTransfer,
          MobilePeerMenuAction.addToMyDevices,
          MobilePeerMenuAction.rename,
          MobilePeerMenuAction.forgetPassword,
          MobilePeerMenuAction.remove,
        ],
      );
      expect(withSavedPassword[1].label, '保存到我的设备');
      expect(withSavedPassword[3].label, '忘记密码');
      expect(withSavedPassword[4].label, '移除');
      expect(withSavedPassword[4].isDestructive, isTrue);

      // Without saved password, Forget Password is omitted.
      final withoutSavedPassword = buildMobilePeerMenuSpecs(
        entry: entry,
        isZh: false,
        canAddToMyDevices: true,
        hasSavedPassword: false,
      );
      expect(
        withoutSavedPassword.map((s) => s.action).toList(),
        const [
          MobilePeerMenuAction.fileTransfer,
          MobilePeerMenuAction.addToMyDevices,
          MobilePeerMenuAction.rename,
          MobilePeerMenuAction.remove,
        ],
      );
      expect(withoutSavedPassword.map((s) => s.label).toList(), [
        'Transfer file',
        'Add to My Devices',
        'Rename',
        'Remove',
      ]);
    });

    testWidgets(
        'renders unified minimal popup menu with zero leaked upstream RustDesk entries',
        (tester) async {
      final sections = buildMobileHomeSections(
        favPeers: const [],
        lanPeers: const [],
        recentPeers: [_peer('153913802', alias: 'Studio Mac')],
      );
      MobilePeerMenuAction? chosen;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => MobileHomeSectionsList(
                sections: sections,
                forceZh: true,
                platformIconBuilder: (_) => const Icon(Icons.laptop_mac),
                onTapPeer: (_) {},
                onToggleFavorite: (_) {},
                onOpenMenu: (entry, pos) async {
                  final items = buildMobilePeerPopupMenuEntries(
                    context: context,
                    entry: entry,
                    isZh: true,
                    canAddToMyDevices: false,
                    hasSavedPassword: false,
                  );
                  chosen = await showMenu<MobilePeerMenuAction>(
                    context: context,
                    position: RelativeRect.fromLTRB(
                        pos.dx, pos.dy, pos.dx, pos.dy),
                    items: items,
                  );
                },
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('mobile_peer_menu_btn_153913802')));
      await tester.pumpAndSettle();

      // Top ID copy row + unified 3 items present (favorites removed).
      expect(find.byKey(const Key('mobile_peer_menu_item_copyId')),
          findsOneWidget);
      expect(find.text('153 913 802'), findsOneWidget);
      expect(find.text('传输文件'), findsOneWidget);
      expect(find.text('收藏'), findsNothing);
      expect(find.text('取消收藏'), findsNothing);
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('移除'), findsOneWidget);
      expect(find.text('忘记密码'), findsNothing);
      expect(find.byKey(const Key('mobile_peer_star_153913802')), findsNothing);

      // Zero leaked upstream RustDesk menu entries.
      for (final forbidden in const [
        'View camera',
        '查看摄像头',
        'Terminal (beta)',
        'Terminal',
        '终端',
        'TCP tunneling',
        'TCP 隧道',
        'RDP',
        'Request approval',
        '请求批准',
        'Force always relay',
        '强制中继',
        'WOL',
        'Wake on LAN',
      ]) {
        expect(find.textContaining(forbidden), findsNothing,
            reason: 'Must not expose legacy menu item "$forbidden"');
      }

      // Remove item uses destructive red color.
      final removeText = tester.widget<Text>(find.text('移除'));
      expect(removeText.style?.color, isNotNull);

      await tester.tap(find.byKey(const Key('mobile_peer_menu_item_copyId')));
      await tester.pumpAndSettle();
      expect(chosen, MobilePeerMenuAction.copyId);

      // Reopen menu and confirm primary action still works.
      await tester.tap(find.byKey(const Key('mobile_peer_menu_btn_153913802')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('传输文件'));
      await tester.pumpAndSettle();
      expect(chosen, MobilePeerMenuAction.fileTransfer);
    });

    test(
        'removeMobileHomePeer on favorited synced/local peer removes favorite AND peer records (local + personal AB)',
        () async {
      final favStore = <String>['153913802', '999999999'];
      final importedFavCalls = <(String, bool)>[];
      final removedImported = <String>[];
      final removedLocal = <String>[];
      final removedLan = <String>[];
      final deletedPersonalAb = <String>[];
      final deletedWritableAb = <String>[];
      var loadFavCount = 0;
      var loadRecentCount = 0;
      var loadLanCount = 0;
      List<String>? notifiedFavs;

      final favoritedSyncedLocal = MobileHomePeerEntry(
        peer: _peer('153913802', alias: 'Studio Mac'),
        isFavorite: true,
        isLan: false,
        online: true,
        sourceTab: PeerTabIndex.fav,
        isSyncedPersonal: true,
        isAccountOnly: false,
        isImportedOnly: false,
      );

      await removeMobileHomePeer(
        entry: favoritedSyncedLocal,
        getFavs: () async => List<String>.from(favStore),
        storeFavs: (favs) async {
          favStore
            ..clear()
            ..addAll(favs);
        },
        loadFavPeers: () => loadFavCount++,
        setImportedFav: (id, fav) async => importedFavCalls.add((id, fav)),
        removeImportedPeer: (id) async => removedImported.add(id),
        removeLocalPeer: (id) async => removedLocal.add(id),
        loadRecentPeers: () => loadRecentCount++,
        removeDiscoveredPeer: (id) async => removedLan.add(id),
        loadLanPeers: () => loadLanCount++,
        onFavoritesUpdated: (favs) => notifiedFavs = List<String>.from(favs),
        deleteFromWritableAb: (id) async => deletedWritableAb.add(id),
        deleteFromPersonalAb: (id) async => deletedPersonalAb.add(id),
      );

      // Favorite status cleaned up.
      expect(favStore, const ['999999999']);
      expect(notifiedFavs, const ['999999999']);
      expect(loadFavCount, 1);
      expect(importedFavCalls, const [('153913802', false)]);
      // Peer record genuinely removed from local store, imported store, AND personal AB.
      expect(removedLocal, const ['153913802']);
      expect(removedImported, const ['153913802']);
      expect(loadRecentCount, 1);
      expect(deletedPersonalAb, const ['153913802']);
      expect(removedLan, isEmpty);
      expect(loadLanCount, 0);
      expect(deletedWritableAb, isEmpty);

      // Also verify favorited account-only peer removes favorite AND deletes from writable AB.
      final favStore2 = <String>['200002'];
      final deletedAb2 = <String>[];
      final removedLocal2 = <String>[];
      final favoritedAccountOnly = MobileHomePeerEntry(
        peer: _peer('200002', alias: 'Cloud Mac'),
        isFavorite: true,
        isLan: false,
        online: true,
        sourceTab: PeerTabIndex.fav,
        isSyncedPersonal: true,
        isAccountOnly: true,
      );

      await removeMobileHomePeer(
        entry: favoritedAccountOnly,
        getFavs: () async => List<String>.from(favStore2),
        storeFavs: (favs) async {
          favStore2
            ..clear()
            ..addAll(favs);
        },
        loadFavPeers: () {},
        setImportedFav: (_, __) async {},
        removeImportedPeer: (_) async {},
        removeLocalPeer: (id) async => removedLocal2.add(id),
        loadRecentPeers: () {},
        removeDiscoveredPeer: (_) async {},
        loadLanPeers: () {},
        deleteFromWritableAb: (id) async => deletedAb2.add(id),
      );

      expect(favStore2, isEmpty);
      expect(deletedAb2, const ['200002']);
      expect(removedLocal2, isEmpty);

      // Also verify favorited LAN peer removes favorite, LAN discovered entry, AND local peer.
      final favStore3 = <String>['300003'];
      final removedLan3 = <String>[];
      final removedLocal3 = <String>[];
      final favoritedLan = MobileHomePeerEntry(
        peer: _peer('300003', alias: 'LAN iMac'),
        isFavorite: true,
        isLan: true,
        online: true,
        sourceTab: PeerTabIndex.fav,
      );

      await removeMobileHomePeer(
        entry: favoritedLan,
        getFavs: () async => List<String>.from(favStore3),
        storeFavs: (favs) async {
          favStore3
            ..clear()
            ..addAll(favs);
        },
        loadFavPeers: () {},
        setImportedFav: (_, __) async {},
        removeImportedPeer: (_) async {},
        removeLocalPeer: (id) async => removedLocal3.add(id),
        loadRecentPeers: () {},
        removeDiscoveredPeer: (id) async => removedLan3.add(id),
        loadLanPeers: () {},
      );

      expect(favStore3, isEmpty);
      expect(removedLan3, const ['300003']);
      expect(removedLocal3, const ['300003']);
    });
  });

  group('Simplified Mobile Settings', () {
    testWidgets(
        'shows consumer essentials on top level and moves server/network/codec/P2P toggles to Advanced sub-page',
        (tester) async {
      var touchTapped = false;
      var keepAwake = true;
      var languageTapped = false;
      var themeTapped = false;
      var serverTapped = false;
      var proxyTapped = false;
      var tcpPunch = false;
      var hwCodec = true;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              return Scaffold(
                appBar: AppBar(title: const Text('设置')),
                body: SettingsList(
                  sections: [
                    SettingsSection(
                      title: const Text('账户'),
                      tiles: [
                        SettingsTile(
                          title: const Text('登录'),
                          leading: const Icon(Icons.person),
                          onPressed: (_) {},
                        ),
                      ],
                    ),
                    ...buildMobileEssentialSettingsSections(
                      context: context,
                      isZh: true,
                      gestureSummary: '增强妙控板',
                      showKeepAwake: true,
                      preventSleepWhileConnected: keepAwake,
                      onTapTouchGesture: () => touchTapped = true,
                      onToggleKeepAwake: (v) => setState(() => keepAwake = v),
                      onTapLanguage: () => languageTapped = true,
                      onTapTheme: () => themeTapped = true,
                      onTapAdvanced: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => StatefulBuilder(
                              builder: (ctx, setAdvState) =>
                                  MobileAdvancedSettingsContent(
                                forceZh: true,
                                showServer: true,
                                showProxy: true,
                                showWebSocket: true,
                                showInsecureTls: true,
                                showDisableUdp: true,
                                showP2p: true,
                                enableTcpPunch: tcpPunch,
                                showDisplaySettings: true,
                                showKeyboardShortcuts: true,
                                showHardwareCodec: true,
                                enableHardwareCodec: hwCodec,
                                onTapServer: () => serverTapped = true,
                                onTapProxy: () => proxyTapped = true,
                                onToggleTcpPunch: (v) =>
                                    setAdvState(() => tcpPunch = v),
                                onToggleHardwareCodec: (v) =>
                                    setAdvState(() => hwCodec = v),
                              ),
                            ),
                          ),
                        );
                      },
                      appVersion: '1.5.3',
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );

      // Top-level consumer essentials are visible.
      expect(find.text('账户'), findsOneWidget);
      expect(find.text('常用'), findsOneWidget);
      expect(find.text('触控手势'), findsOneWidget);
      expect(find.text('保持屏幕常亮'), findsOneWidget);
      expect(find.text('语言'), findsOneWidget);
      expect(find.text('主题外观'), findsOneWidget);
      // Even under a default SettingsList() without explicit iOS platform,
      // _mobileNavigationTile must render trailing values once (never duplicated).
      expect(find.text('浅色'), findsOneWidget);
      expect(find.text('高级设置'), findsOneWidget);
      expect(find.text('关于'), findsOneWidget);
      expect(find.text('KapiDesk 版本'), findsOneWidget);
      expect(find.text('v1.5.3'), findsOneWidget);

      // Clutter & advanced debugging options are NOT on top-level Settings.
      for (final absentOnMain in const [
        'rustdesk.com',
        'Privacy Statement',
        'Deploy',
        '2FA',
        'Recording',
        'Show terminal extra keys',
        'note-at-conn-end',
        'ID / 中继服务器',
        'Socks5 / HTTP(S) 代理',
        '使用 WebSocket',
        '启用 TCP 打洞',
        '启用 UDP 打洞',
        '启用硬件编解码',
      ]) {
        expect(find.textContaining(absentOnMain), findsNothing,
            reason: 'Top-level Settings must not show "$absentOnMain"');
      }

      // Interact with top-level essential tiles.
      await tester
          .tap(find.byKey(const Key('mobile_settings_touch_gesture_tile')));
      expect(touchTapped, isTrue);

      await tester.tap(find.byKey(const Key('mobile_settings_language_tile')));
      expect(languageTapped, isTrue);

      await tester.tap(find.byKey(const Key('mobile_settings_theme_tile')));
      expect(themeTapped, isTrue);

      // Navigate into Advanced Settings sub-page.
      await tester.ensureVisible(
          find.byKey(const Key('mobile_settings_advanced_tile')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mobile_settings_advanced_tile')));
      await tester.pumpAndSettle();

      // Advanced sub-page preserves server/network/proxy/P2P/codec toggles.
      expect(find.text('服务器与网络'), findsOneWidget);
      expect(find.text('ID / 中继服务器'), findsOneWidget);
      expect(find.text('Socks5 / HTTP(S) 代理'), findsOneWidget);
      expect(find.text('使用 WebSocket'), findsOneWidget);
      expect(find.text('直连与穿透'), findsOneWidget);
      expect(find.text('启用 TCP 打洞'), findsOneWidget);

      await tester.tap(find.byKey(const Key('mobile_adv_server_tile')));
      expect(serverTapped, isTrue);

      await tester.tap(find.byKey(const Key('mobile_adv_proxy_tile')));
      expect(proxyTapped, isTrue);
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('mobile_adv_hwcodec_tile')),
        200,
        scrollable: find
            .descendant(
              of: find.byType(MobileAdvancedSettingsContent),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(find.text('显示与编解码'), findsOneWidget);
      expect(find.text('启用硬件编解码'), findsOneWidget);

      // Removed clutter stays absent even inside Advanced Settings.
      for (final removedEverywhere in const [
        'rustdesk.com',
        'Deploy',
        '2FA',
        'Recording',
        'Show terminal extra keys',
      ]) {
        expect(find.textContaining(removedEverywhere), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders English labels cleanly without FFI', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => SettingsList(
                sections: buildMobileEssentialSettingsSections(
                  context: context,
                  isZh: false,
                  gestureSummary: 'Enhanced Trackpad',
                  showKeepAwake: true,
                  preventSleepWhileConnected: true,
                  onTapTouchGesture: () {},
                  onToggleKeepAwake: (_) {},
                  onTapLanguage: () {},
                  onTapTheme: () {},
                  onTapAdvanced: () {},
                  appVersion: '1.5.3',
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.text('General'), findsOneWidget);
      expect(find.text('Touch & Trackpad'), findsOneWidget);
      expect(find.text('Keep screen on'), findsOneWidget);
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('Appearance'), findsOneWidget);
      expect(find.text('Advanced Settings'), findsOneWidget);
      expect(find.text('About'), findsOneWidget);
      expect(find.text('KapiDesk Version'), findsOneWidget);
      expect(find.text('v1.5.3'), findsOneWidget);
      expect(find.textContaining('rustdesk.com'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'About section exposes Check for Updates, Download Page, and full build version aligned with macOS',
        (tester) async {
      var checkCount = 0;
      var downloadCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => SettingsList(
                sections: buildMobileEssentialSettingsSections(
                  context: context,
                  isZh: true,
                  gestureSummary: '增强妙控板',
                  showKeepAwake: true,
                  preventSleepWhileConnected: true,
                  onTapTouchGesture: () {},
                  onToggleKeepAwake: (_) {},
                  onTapLanguage: () {},
                  onTapTheme: () {},
                  onTapAdvanced: () {},
                  appVersion: '1.5.3+230',
                  onCheckUpdate: () => checkCount++,
                  onOpenDownloadPage: () => downloadCount++,
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.text('v1.5.3+230'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('mobile_settings_check_update_tile')),
      );
      await tester.pumpAndSettle();
      expect(find.text('检查更新'), findsOneWidget);
      await tester.tap(find.byKey(const Key('mobile_settings_check_update_tile')));

      await tester.ensureVisible(
        find.byKey(const Key('mobile_settings_download_page_tile')),
      );
      await tester.pumpAndSettle();
      expect(find.text('打开下载页'), findsOneWidget);
      await tester
          .tap(find.byKey(const Key('mobile_settings_download_page_tile')));
      expect(checkCount, 1);
      expect(downloadCount, 1);
    });

    testWidgets(
        'renders identical grouped iOS-style Settings layout on both Android and iOS targets without hiding shortcut status',
        (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final targetPlatform in const [
        TargetPlatform.android,
        TargetPlatform.iOS,
      ]) {
        var keepAwake = true;
        var toggleCount = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: targetPlatform),
            home: StatefulBuilder(
              builder: (context, setState) => Scaffold(
                body: SettingsList(
                  platform: kMobileSettingsPlatform,
                  sections: buildMobileEssentialSettingsSections(
                    context: context,
                    isZh: true,
                    gestureSummary: '直觉触屏（单指移屏 · 双指滚动）',
                    showKeepAwake: true,
                    preventSleepWhileConnected: keepAwake,
                    onTapTouchGesture: () {},
                    onToggleKeepAwake: (v) {
                      toggleCount++;
                      setState(() => keepAwake = v);
                    },
                    onTapLanguage: () {},
                    onTapTheme: () {},
                    onTapAdvanced: () {},
                    appVersion: '1.5.3+230',
                    onCheckUpdate: () {},
                    onOpenDownloadPage: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(CupertinoSwitch), findsOneWidget,
            reason: '$targetPlatform must render unified CupertinoSwitch');
        // Navigation rows must render bundled Material chevrons rather than
        // settings_ui's unbundled CupertinoIcons.chevron_forward (which shows '?').
        final mainIcons = tester.widgetList<Icon>(find.byType(Icon)).toList();
        expect(
          mainIcons.where((i) => i.icon?.fontFamily == 'CupertinoIcons'),
          isEmpty,
          reason:
              '$targetPlatform mobile Settings must not render unbundled CupertinoIcons glyphs',
        );
        expect(
          find.byIcon(Icons.chevron_right_rounded),
          findsNWidgets(6),
        );
        expect(find.text('直觉触屏（单指移屏 · 双指滚动）'), findsOneWidget);
        expect(find.text('浅色'), findsOneWidget);
        expect(find.text('v1.5.3+230'), findsOneWidget);
        // Tapping the switch directly toggles once, and tapping the row label also toggles once.
        await tester.tap(find.byType(CupertinoSwitch));
        await tester.pumpAndSettle();
        expect(keepAwake, isFalse);
        expect(toggleCount, 1);
        await tester.tap(find.text('保持屏幕常亮'));
        await tester.pumpAndSettle();
        expect(keepAwake, isTrue);
        expect(toggleCount, 2);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: targetPlatform),
            home: const MobileAdvancedSettingsContent(
              forceZh: true,
              showDisplaySettings: true,
              showKeyboardShortcuts: true,
              keyboardShortcutsEnabled: true,
              showHardwareCodec: true,
              enableHardwareCodec: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(CupertinoSwitch), findsOneWidget,
            reason: '$targetPlatform Advanced Settings must match iOS switches');
        final advIcons = tester.widgetList<Icon>(find.byType(Icon)).toList();
        expect(
          advIcons.where((i) => i.icon?.fontFamily == 'CupertinoIcons'),
          isEmpty,
          reason:
              '$targetPlatform Advanced Settings must not render unbundled CupertinoIcons glyphs',
        );
        expect(find.byIcon(Icons.chevron_right_rounded), findsNWidgets(2));
        expect(find.text('已开启'), findsOneWidget,
            reason:
                '$targetPlatform must display keyboard shortcuts enabled value');
        final advAppBar = tester.widget<AppBar>(find.byType(AppBar));
        expect(advAppBar.centerTitle, isTrue);
        expect(find.byIcon(Icons.arrow_back_ios), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets(
        'MobileKeyboardShortcutsPage AppBar uses centered title and unified back icon on Android and iOS',
        (tester) async {
      for (final targetPlatform in const [
        TargetPlatform.android,
        TargetPlatform.iOS,
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: targetPlatform),
            home: Scaffold(
              appBar: buildMobileKeyboardShortcutsAppBar(
                onBack: () {},
                title: '键盘快捷键',
                resetTooltip: '恢复默认',
                onReset: () {},
              ),
              body: const SizedBox.shrink(),
            ),
          ),
        );
        final appBar = tester.widget<AppBar>(find.byType(AppBar));
        expect(appBar.centerTitle, isTrue,
            reason: '$targetPlatform must center Keyboard Shortcuts AppBar');
        expect(find.byIcon(Icons.arrow_back_ios), findsOneWidget);
        expect(find.byIcon(Icons.restore), findsOneWidget);
      }
    });
  });
}
