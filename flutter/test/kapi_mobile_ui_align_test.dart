import 'package:flutter/material.dart';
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
    test('builds exact 4-item minimal menu across local, fav, LAN, personal, shared, imported peers',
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
            MobilePeerMenuAction.toggleFavorite,
            MobilePeerMenuAction.rename,
            MobilePeerMenuAction.remove,
          ],
        );
        expect(specs[0].label, '传输文件');
        expect(specs[1].label, entry.isFavorite ? '取消收藏' : '收藏');
        expect(specs[2].label, '重命名');
        expect(specs[3].label, '移除');
        expect(specs[3].isDestructive, isTrue);
        expect(specs[3].dividerBefore, isTrue);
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

      // Unified 4 items present.
      expect(find.text('传输文件'), findsOneWidget);
      expect(find.text('收藏'), findsOneWidget);
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('移除'), findsOneWidget);
      expect(find.text('忘记密码'), findsNothing);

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

      await tester.tap(find.text('传输文件'));
      await tester.pumpAndSettle();
      expect(chosen, MobilePeerMenuAction.fileTransfer);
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
  });
}
