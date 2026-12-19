import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/remote_input.dart' show RawKeyFocusScope;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_connection_dialogs.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_control_center.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_pip.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_server_card.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart'
    show isLocalInteractiveFocusNode;
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/input_model.dart' show InputModel;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

class _FakeInputModel extends Fake implements InputModel {}

class _FakeFfi extends Fake implements FFI {
  @override
  bool closed = false;

  @override
  SessionID sessionId = const Uuid().v4obj();
}

class _CrossOsShortcutBinding extends Fake implements RustdeskImpl {
  bool swapEnabled = false;
  final List<({String name, bool alt, bool ctrl, bool shift, bool command})>
      dispatched = [];

  @override
  bool sessionGetToggleOptionSync({
    required UuidValue sessionId,
    required String arg,
    dynamic hint,
  }) =>
      arg == 'allow_swap_key' ? swapEnabled : false;

  @override
  Future<void> sessionInputKey({
    required UuidValue sessionId,
    required String name,
    required bool down,
    required bool press,
    required bool alt,
    required bool ctrl,
    required bool shift,
    required bool command,
    dynamic hint,
  }) async {
    dispatched.add((
      name: name,
      alt: alt,
      ctrl: ctrl,
      shift: shift,
      command: command,
    ));
  }
}

class _TestQualityMonitorModel extends QualityMonitorModel {
  _TestQualityMonitorModel() : super(WeakReference(_FakeFfi()));

  bool _visible = false;

  @override
  bool get show => _visible;

  set visible(bool value) {
    if (_visible == value) return;
    _visible = value;
    notifyListeners();
  }

  @override
  ({String label, bool isDirect})? get connectionRoute =>
      (label: 'P2P 直连', isDirect: true);
}

Display _display(int w, int h, {bool virtual = false}) {
  final d = Display();
  d.width = w;
  d.height = h;
  if (virtual) {
    d.originalWidth = kVirtualDisplayResolutionValue;
    d.originalHeight = kVirtualDisplayResolutionValue;
  } else {
    d.originalWidth = w;
    d.originalHeight = h;
  }
  return d;
}

Widget _wrap(Widget child, {Brightness brightness = Brightness.dark, Size size = const Size(480, 320)}) {
  return MaterialApp(
    themeAnimationDuration: Duration.zero,
    theme: ThemeData(brightness: brightness),
    home: Scaffold(
      body: SizedBox(width: size.width, height: size.height, child: child),
    ),
  );
}

void main() {
  setUp(() {
    kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
  });

  tearDown(() {
    kapiTranslateOverride = null;
    kapiMacDesktopUiOverride = null;
  });

  group('UU Multi-Monitor Display Tabs (on-demand All Displays)', () {
    test('lists physical & virtual displays directly and keeps All Displays on-demand', () {
      final displays = [
        _display(2560, 1440),
        _display(3840, 2160),
        _display(1920, 1080, virtual: true),
      ];

      final defaultTabs = buildKapiDisplayTabItems(
        displays: displays,
        currentDisplay: 0,
        hiddenDisplays: const {},
        showAllDisplaysTab: false,
        isSupportMultiDisplay: true,
        isMultiDevice: false,
        isZh: true,
      );
      expect(defaultTabs.length, 3);
      expect(defaultTabs[0].label, '显示屏 1');
      expect(defaultTabs[0].resolutionText, '2560×1440');
      expect(defaultTabs[0].isActive, isTrue);
      expect(defaultTabs[1].label, '显示屏 2');
      expect(defaultTabs[1].resolutionText, '3840×2160');
      expect(defaultTabs[2].label, '虚拟屏 1');
      expect(defaultTabs[2].isVirtual, isTrue);
      expect(defaultTabs.any((t) => t.isAllDisplays), isFalse);

      // Opening All Displays on-demand appends the merged tab.
      final withAll = buildKapiDisplayTabItems(
        displays: displays,
        currentDisplay: kAllDisplayValue,
        hiddenDisplays: const {},
        showAllDisplaysTab: true,
        isSupportMultiDisplay: true,
        isMultiDevice: false,
        isZh: true,
      );
      expect(withAll.length, 4);
      expect(withAll.last.isAllDisplays, isTrue);
      expect(withAll.last.displayIndex, kAllDisplayValue);
      expect(withAll.last.isActive, isTrue);
      expect(withAll.last.closable, isTrue);
    });

    test('uses compact short labels in multi-device mode and never drops to zero tabs', () {
      final displays = [_display(2560, 1440), _display(1920, 1080)];
      final compactTabs = buildKapiDisplayTabItems(
        displays: displays,
        currentDisplay: 1,
        hiddenDisplays: const {0, 1},
        showAllDisplaysTab: false,
        isSupportMultiDisplay: true,
        isMultiDevice: true,
        isZh: true,
      );
      expect(compactTabs.length, 1);
      expect(compactTabs.single.displayIndex, 1);
      expect(compactTabs.single.label, '屏 2');
      expect(compactTabs.single.resolutionText, isNull);
      expect(compactTabs.single.closable, isFalse);
    });

    test('KapiRemoteDisplayTabsState manages hidden displays, on-demand merged tab, and pruning', () {
      final state = KapiRemoteDisplayTabsState();
      addTearDown(state.dispose);

      expect(state.showAllDisplaysTab, isFalse);
      state.openAllDisplaysTab();
      expect(state.showAllDisplaysTab, isTrue);
      state.hideDisplayTab(1);
      expect(state.hiddenDisplays, {1});
      expect(
        state.resolveFallbackDisplay(closingDisplay: 0, displayCount: 3),
        2,
      );

      // Hot-unplugging down to 1 monitor prunes out-of-range hidden indices & closes merged tab.
      state.pruneForDisplayCount(1);
      expect(state.hiddenDisplays, isEmpty);
      expect(state.showAllDisplaysTab, isFalse);
    });
  });

  group('Real-Data Signal & Quality Monitor HUD', () {
    test('parses RTT strings and maps tiers accurately', () {
      expect(parseKapiDelayMs(null), isNull);
      expect(parseKapiDelayMs('-'), isNull);
      expect(parseKapiDelayMs('18'), 18);
      expect(parseKapiDelayMs('42.6ms'), 43);
      expect(resolveKapiSignalLevel(18), KapiSignalLevel.excellent);
      expect(resolveKapiSignalLevel(60), KapiSignalLevel.good);
      expect(resolveKapiSignalLevel(120), KapiSignalLevel.fair);
      expect(resolveKapiSignalLevel(240), KapiSignalLevel.poor);
      expect(resolveKapiSignalLevel(null), KapiSignalLevel.unknown);
    });

    testWidgets('KapiSessionSignalPill and KapiQualityMonitorHud render real metrics without fake fields',
        (tester) async {
      final qm = _TestQualityMonitorModel();
      qm.updateQualityStatus({
        'delay': '24',
        'speed': '3.4 MB/s',
        'target_bitrate': '8000',
        'codec_format': 'H265',
        'chroma': 'I420',
        'decode_mode': 'HW VideoToolbox',
        'decode_ms': '2.1',
      });
      var tapped = false;

      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              KapiSessionSignalPill(
                qualityMonitorModel: qm,
                startedAt: DateTime.now().subtract(const Duration(seconds: 65)),
                onTap: () {
                  tapped = true;
                  qm.visible = !qm.show;
                },
              ),
              KapiQualityMonitorHud(qualityMonitorModel: qm),
            ],
          ),
        ),
      );

      expect(find.byKey(const Key('kapi_remote_signal_pill')), findsOneWidget);
      expect(find.text('24ms'), findsOneWidget);
      // HUD stays hidden when qm.show is false.
      expect(find.byKey(const Key('kapi_quality_monitor_hud')), findsNothing);

      await tester.tap(find.byKey(const Key('kapi_remote_signal_pill')));
      await tester.pump();
      expect(tapped, isTrue);
      expect(find.byKey(const Key('kapi_quality_monitor_hud')), findsOneWidget);
      expect(find.text('3.4 MB/s'), findsOneWidget);
      expect(find.text('H265 · I420'), findsOneWidget);
      expect(find.text('HW VideoToolbox (2.1ms)'), findsOneWidget);
      expect(find.text('P2P 直连'), findsOneWidget);
      // Zero synthetic packet loss fields.
      expect(find.textContaining('丢包'), findsNothing);
    });
  });

  group('Ultra-Minimal Connection Status Dialogs & Auto-Hiding CM Edge Ear', () {
    testWidgets('KapiMinimalLoadingCard renders concise spinner + cancel in Light & Dark',
        (tester) async {
      var canceled = false;
      await tester.pumpWidget(
        _wrap(
          KapiMinimalLoadingCard(
            text: '正在连接...',
            showCancel: true,
            onCancel: () => canceled = true,
          ),
          brightness: Brightness.dark,
        ),
      );
      expect(find.byKey(const Key('kapi_minimal_loading_dialog')), findsOneWidget);
      expect(find.text('正在连接...'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_minimal_loading_cancel_btn')));
      expect(canceled, isTrue);

      await tester.pumpWidget(
        _wrap(
          const KapiMinimalLoadingCard(
            text: '等待画面...',
            showCancel: false,
          ),
          brightness: Brightness.light,
        ),
      );
      expect(find.byKey(const Key('kapi_minimal_loading_cancel_btn')), findsNothing);
    });

    testWidgets('KapiMinimalStatusDialog renders compact actions and fires callbacks',
        (tester) async {
      String? picked;
      await tester.pumpWidget(
        _wrap(
          KapiMinimalStatusDialog(
            icon: Icons.devices_rounded,
            title: '设备正在被使用',
            message: '同事 张三 正在控制这台设备',
            actions: [
              KapiStatusDialogAction(
                key: const Key('act_cancel'),
                label: '取消',
                onPressed: () => picked = 'cancel',
              ),
              KapiStatusDialogAction(
                key: const Key('act_takeover'),
                label: '接管控制',
                primary: true,
                onPressed: () => picked = 'takeover',
              ),
            ],
          ),
        ),
      );
      expect(find.text('设备正在被使用'), findsOneWidget);
      await tester.tap(find.byKey(const Key('act_takeover')));
      expect(picked, 'takeover');
    });

    test('KapiCmWindowSizeController transitions capsule <-> edgeEar and reconciles chat open',
        () async {
      final sizes = <Size>[];
      final gate = Completer<void>();
      var chatOpen = false;
      var step = 0;

      final ctrl = KapiCmWindowSizeController(
        resize: (s) async {
          sizes.add(s);
          if (step++ == 1) {
            await gate.future;
          }
        },
      );

      final capsuleWindowSize = resolveKapiCmCapsuleWindowSize();
      final edgeEarWindowSize = resolveKapiCmEdgeEarWindowSize();

      // 1. Collapse to platform-aware capsule outer window (284x60 on Windows, 268x52 elsewhere)
      await ctrl.setCollapsed(
        true,
        canCollapseNow: () => !chatOpen,
        isChatOpenNow: () => chatOpen,
      );
      expect(sizes, [capsuleWindowSize]);
      expect(ctrl.collapsed, isTrue);
      expect(ctrl.edgeHidden, isFalse);

      // 2. Auto-hide to platform-aware right-edge ear outer window (64x60 on Windows, 48x52 elsewhere) while chat opens mid-flight
      final edgeFuture = ctrl.setEdgeHidden(
        true,
        canCollapseNow: () => !chatOpen,
        isChatOpenNow: () => chatOpen,
      );
      await Future<void>.delayed(Duration.zero);
      expect(sizes, [capsuleWindowSize, edgeEarWindowSize]);

      chatOpen = true;
      gate.complete();
      await edgeFuture;

      // Post-await reconciliation immediately restores 700x490 open-chat window.
      expect(
        sizes,
        [
          capsuleWindowSize,
          edgeEarWindowSize,
          kConnectionManagerWindowSizeOpenChat,
        ],
      );
      expect(ctrl.collapsed, isFalse);
      expect(ctrl.edgeHidden, isFalse);
      expect(ctrl.windowNeedsRestore, isFalse);
    });

    testWidgets('KapiConnectionCardContent renders 48x52 right-edge ear and 268x52 capsule without overflow',
        (tester) async {
      var revealed = false;
      await tester.pumpWidget(
        _wrap(
          KapiConnectionCardContent(
            peerName: 'MacBook Pro',
            peerId: '123456789',
            authorized: true,
            disconnected: false,
            collapsed: true,
            edgeHidden: true,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:08:42',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: const [],
            showAccept: false,
            showElevation: false,
            onRevealFromEdge: () => revealed = true,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () {},
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: kKapiCmEdgeEarWindowSize,
        ),
      );
      expect(find.byKey(const Key('kapi_cm_edge_ear')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_cm_edge_ear')));
      expect(revealed, isTrue);

      await tester.pumpWidget(
        _wrap(
          KapiConnectionCardContent(
            peerName: 'MacBook Pro',
            peerId: '123456789',
            authorized: true,
            disconnected: false,
            collapsed: true,
            edgeHidden: false,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:08:42',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: const [],
            showAccept: false,
            showElevation: false,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () {},
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: kKapiCmCapsuleWindowSize,
        ),
      );
      expect(find.byKey(const Key('kapi_cm_collapsed_pill')), findsOneWidget);
      expect(find.text('MacBook Pro'), findsOneWidget);
      expect(find.text('00:08:42'), findsOneWidget);
      expect(find.text('123456789'), findsNothing);
    });

    testWidgets('Round 1 regressions: unique status dialog key, consistent RTT on 0 FPS, unauthorized peerId visible, safe registry remove',
        (tester) async {
      // 1. KapiMinimalStatusDialog with explicit key must not duplicate Key on child Dialog.
      await tester.pumpWidget(
        _wrap(
          KapiMinimalStatusDialog(
            key: const Key('kapi_owner_takeover_dialog'),
            icon: Icons.devices_rounded,
            title: '设备正在被使用',
            message: '当前已有其他会话',
            actions: [
              KapiStatusDialogAction(label: 'Cancel', onPressed: () {}),
              KapiStatusDialogAction(label: 'Co-Connect', onPressed: () {}),
              KapiStatusDialogAction(
                label: 'Take Over Control',
                primary: true,
                onPressed: () {},
              ),
            ],
          ),
          size: const Size(360, 320),
        ),
      );
      expect(find.byKey(const Key('kapi_owner_takeover_dialog')), findsOneWidget);

      // 2. Pill and HUD must agree on delay even when FPS is 0 or delay includes "ms".
      final qm = _TestQualityMonitorModel()..visible = true;
      qm.data.fps = '0';
      qm.data.delay = '240ms';
      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              KapiSessionSignalPill(
                qualityMonitorModel: qm,
                startedAt: DateTime.now(),
                onTap: () {},
              ),
              KapiQualityMonitorHud(qualityMonitorModel: qm),
            ],
          ),
        ),
      );
      expect(find.text('240ms'), findsNWidgets(2));
      expect(find.textContaining('msms'), findsNothing);
      expect(find.text('0ms'), findsNothing);

      // 3. Unauthorized incoming request MUST still display true peerId to prevent spoofing,
      // and tight transient constraints must fall back without RenderFlex overflow.
      await tester.pumpWidget(
        _wrap(
          KapiConnectionCardContent(
            peerName: 'IT Support',
            peerId: '998877665',
            authorized: false,
            disconnected: false,
            collapsed: false,
            canCollapse: false,
            sessionTypeTag: null,
            durationText: '00:00:00',
            avatarWidget: null,
            showChatButton: false,
            isFileTransferChat: false,
            showPermissions: false,
            canModifyPermissions: true,
            permissions: const [],
            showAccept: true,
            showElevation: false,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () {},
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: const Size(300, 300),
        ),
      );
      expect(find.text('IT Support'), findsOneWidget);
      expect(find.text('998877665'), findsOneWidget);

      // Transient shrink constraint with collapsed=false still renders ear cleanly (zero overflow).
      await tester.pumpWidget(
        _wrap(
          KapiConnectionCardContent(
            peerName: 'MacBook Pro',
            peerId: '123456789',
            authorized: true,
            disconnected: false,
            collapsed: false,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:01:00',
            avatarWidget: null,
            showChatButton: false,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: const [],
            showAccept: false,
            showElevation: false,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () {},
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: kKapiCmEdgeEarWindowSize,
        ),
      );
      expect(find.byKey(const Key('kapi_cm_edge_ear')), findsOneWidget);

      // 4. KapiRemoteDisplayTabsRegistry.remove must not crash active ListenableBuilder during unmount.
      final regState = KapiRemoteDisplayTabsRegistry.of('peer-safe-remove');
      await tester.pumpWidget(
        _wrap(
          ListenableBuilder(
            listenable: regState,
            builder: (_, __) => const Text('listening'),
          ),
        ),
      );
      KapiRemoteDisplayTabsRegistry.remove('peer-safe-remove');
      await tester.pumpWidget(_wrap(const SizedBox.shrink()));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'CM buttons fire under mouse micro-drift while dedicated drag regions still start window drag',
        (tester) async {
      Future<void> mouseSloppyClick(Finder target) async {
        final center = tester.getCenter(target);
        final gesture = await tester.startGesture(
          center,
          kind: PointerDeviceKind.mouse,
        );
        // 4px exceeds Flutter desktop's 2px kPrecisePointerPanSlop: previously
        // the whole-card GestureDetector(onPanStart) stole every click here.
        await gesture.moveBy(const Offset(4, 2));
        await tester.pump();
        await gesture.up();
        await tester.pump();
      }

      var dragStarts = 0;
      var revealed = 0;
      var expanded = 0;
      var collapsed = 0;
      var chatOpened = 0;
      var disconnected = 0;
      String? toggledPerm;

      // 1. Edge ear (48x52): sloppy mouse click must reveal, never drag.
      await tester.pumpWidget(
        _wrap(
          KapiConnectionCardContent(
            peerName: 'MacBook Pro',
            peerId: '123456789',
            authorized: true,
            disconnected: false,
            collapsed: true,
            edgeHidden: true,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:08:42',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: const [],
            showAccept: false,
            showElevation: false,
            onDragWindowStart: () => dragStarts++,
            onRevealFromEdge: () => revealed++,
            onToggleCollapsed: () {},
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () {},
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: kKapiCmEdgeEarWindowSize,
        ),
      );
      await mouseSloppyClick(find.byKey(const Key('kapi_cm_edge_ear')));
      expect(revealed, 1);
      expect(dragStarts, 0);

      // 2. Collapsed capsule (268x52): sloppy mouse click on Permissions &
      // Disconnect buttons must trigger actions, while dragging the label area
      // triggers window dragging.
      await tester.pumpWidget(
        _wrap(
          KapiConnectionCardContent(
            peerName: 'MacBook Pro',
            peerId: '123456789',
            authorized: true,
            disconnected: false,
            collapsed: true,
            edgeHidden: false,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:08:42',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: const [],
            showAccept: false,
            showElevation: false,
            onDragWindowStart: () => dragStarts++,
            onToggleCollapsed: () => expanded++,
            onOpenChat: () {},
            onTogglePermission: (_, __) {},
            onDisconnect: () => disconnected++,
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: kKapiCmCapsuleWindowSize,
        ),
      );
      await mouseSloppyClick(find.byKey(const Key('kapi_cm_expand_btn')));
      await mouseSloppyClick(
          find.byKey(const Key('kapi_cm_mini_disconnect_btn')));
      expect(expanded, 1);
      expect(disconnected, 1);
      expect(dragStarts, 0);

      final pillDragGesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('kapi_cm_pill_drag_area'))),
        kind: PointerDeviceKind.mouse,
      );
      await pillDragGesture.moveBy(const Offset(16, 0));
      await tester.pump();
      await pillDragGesture.up();
      await tester.pump();
      expect(dragStarts, 1);

      // 3. Expanded card (300x490): sloppy mouse clicks on Chat, Minimize,
      // Permission chip, and Disconnect must all fire; dragging peer header
      // still triggers window drag.
      await tester.pumpWidget(
        _wrap(
          KapiConnectionCardContent(
            peerName: 'MacBook Pro',
            peerId: '123456789',
            authorized: true,
            disconnected: false,
            collapsed: false,
            canCollapse: true,
            sessionTypeTag: null,
            durationText: '00:08:42',
            avatarWidget: null,
            showChatButton: true,
            isFileTransferChat: false,
            showPermissions: true,
            canModifyPermissions: true,
            permissions: const [
              KapiCmPermissionItem(
                name: 'keyboard',
                label: 'Keyboard',
                tooltip: 'Keyboard',
                icon: Icons.keyboard_outlined,
                enabled: true,
              ),
            ],
            showAccept: false,
            showElevation: false,
            onDragWindowStart: () => dragStarts++,
            onToggleCollapsed: () => collapsed++,
            onOpenChat: () => chatOpened++,
            onTogglePermission: (name, _) => toggledPerm = name,
            onDisconnect: () => disconnected++,
            onAccept: () {},
            onAcceptAndElevate: () {},
            onElevate: () {},
            onCloseDisconnected: () {},
          ),
          size: kConnectionManagerWindowSizeClosedChat,
        ),
      );
      await mouseSloppyClick(find.byKey(const Key('kapi_cm_chat_btn')));
      await mouseSloppyClick(find.byKey(const Key('kapi_cm_collapse_btn')));
      await mouseSloppyClick(find.byKey(const Key('kapi_cm_perm_keyboard')));
      await mouseSloppyClick(find.byKey(const Key('kapi_cm_disconnect_btn')));
      expect(chatOpened, 1);
      expect(collapsed, 1);
      expect(toggledPerm, 'keyboard');
      expect(disconnected, 2);
      expect(dragStarts, 1);

      final cardDragGesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('kapi_cm_card_drag_area'))),
        kind: PointerDeviceKind.mouse,
      );
      await cardDragGesture.moveBy(const Offset(18, 4));
      await tester.pump();
      await cardDragGesture.up();
      await tester.pump();
      expect(dragStarts, 2);
    });

    testWidgets(
        'buildRemoteBlock(absorbPointer: false) never latches AbsorbPointer over CM clicks while default still absorbs',
        (tester) async {
      final cmBlock = true.obs;
      var cmClicks = 0;
      await tester.pumpWidget(
        _wrap(
          buildRemoteBlock(
            block: cmBlock,
            mask: false,
            absorbPointer: false,
            child: ElevatedButton(
              key: const Key('cm_unblocked_btn'),
              onPressed: () => cmClicks++,
              child: const Text('Click'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('cm_unblocked_btn')));
      await tester.pump();
      expect(cmClicks, 1);

      // Default absorbPointer: true (used by Settings / Chat) still blocks.
      final settingsBlock = true.obs;
      var settingsClicks = 0;
      await tester.pumpWidget(
        _wrap(
          buildRemoteBlock(
            block: settingsBlock,
            mask: false,
            child: ElevatedButton(
              key: const Key('settings_blocked_btn'),
              onPressed: () => settingsClicks++,
              child: const Text('Locked'),
            ),
          ),
        ),
      );
      await tester.tap(
        find.byKey(const Key('settings_blocked_btn')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(settingsClicks, 0);
    });

    test(
        'dispatchKapiCrossOsShortcut pre-compensates ctrl/command when allow_swap_key is enabled',
        () async {
      RustdeskImpl? previousBinding;
      try {
        previousBinding = platformFFI.ffiBind;
      } catch (_) {
        previousBinding = null;
      }
      final binding = _CrossOsShortcutBinding();
      platformFFI.setBindingForTesting(binding);
      addTearDown(() {
        if (previousBinding != null) {
          platformFFI.setBindingForTesting(previousBinding);
        }
      });
      final ffi = _FakeFfi();
      final shortcuts = buildKapiCrossOsQuickShortcuts(
        peerPlatform: kPeerPlatformMacOS,
        isZh: true,
      );
      final spotlight = shortcuts.firstWhere((s) => s.id == 'mac_spotlight');
      final missionControl =
          shortcuts.firstWhere((s) => s.id == 'mac_mission_control');

      // With swap OFF: Spotlight sends command=true, Mission Control sends ctrl=true.
      binding.swapEnabled = false;
      await dispatchKapiCrossOsShortcut(ffi, spotlight);
      await dispatchKapiCrossOsShortcut(ffi, missionControl);
      expect(binding.dispatched[0],
          (name: 'VK_SPACE', alt: false, ctrl: false, shift: false, command: true));
      expect(binding.dispatched[1],
          (name: 'VK_UP', alt: false, ctrl: true, shift: false, command: false));

      // With swap ON (default on Windows -> macOS): pre-compensated so Rust's
      // swap_modifier_key restores exact ⌘+Space and ⌃+↑ on macOS.
      binding.dispatched.clear();
      binding.swapEnabled = true;
      await dispatchKapiCrossOsShortcut(ffi, spotlight);
      await dispatchKapiCrossOsShortcut(ffi, missionControl);
      expect(binding.dispatched[0],
          (name: 'VK_SPACE', alt: false, ctrl: true, shift: false, command: false));
      expect(binding.dispatched[1],
          (name: 'VK_UP', alt: false, ctrl: false, shift: false, command: true));
    });

    testWidgets(
        'isLocalInteractiveFocusNode treats RawKeyFocusScope unfocus as passive while protecting Control Center, inputs, and buttons',
        (tester) async {
      final tabANode = FocusNode(debugLabel: 'tabA');
      final tabBNode = FocusNode(debugLabel: 'tabB');
      final controlCenterScope = FocusScopeNode(debugLabel: 'controlCenter');
      final textNode = FocusNode(debugLabel: 'localText');
      final buttonNode = FocusNode(debugLabel: 'localButton');
      addTearDown(() {
        tabANode.dispose();
        tabBNode.dispose();
        controlCenterScope.dispose();
        textNode.dispose();
        buttonNode.dispose();
      });

      late BuildContext pageContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                pageContext = ctx;
                return Column(
                  children: [
                    RawKeyFocusScope(
                      focusNode: tabANode,
                      inputModel: _FakeInputModel(),
                      child: const SizedBox(width: 20, height: 20),
                    ),
                    RawKeyFocusScope(
                      focusNode: tabBNode,
                      inputModel: _FakeInputModel(),
                      child: const SizedBox(width: 20, height: 20),
                    ),
                    FocusScope(
                      node: controlCenterScope,
                      child: const SizedBox(width: 20, height: 20),
                    ),
                    TextField(focusNode: textNode),
                    ElevatedButton(
                      focusNode: buttonNode,
                      onPressed: () {},
                      child: const Text('Action'),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );

      // 1. Alt+Tab blur -> unfocus moves primaryFocus to Tab A's RawKeyFocusScope
      // child FocusScopeNode. Must be treated as passive (false) so onWindowFocus
      // restores remote focus immediately on Windows.
      tabANode.requestFocus();
      await tester.pump();
      tabANode.unfocus();
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isA<FocusScopeNode>());
      expect(
        isLocalInteractiveFocusNode(
          context: pageContext,
          remoteKeyFocusNode: tabANode,
        ),
        isFalse,
      );

      // 2. Multi-tab switch (Tab A unfocused -> Tab B checks). Tab A's child
      // RawKeyFocusScope must ALSO be treated as passive (false) for Tab B.
      expect(
        isLocalInteractiveFocusNode(
          context: pageContext,
          remoteKeyFocusNode: tabBNode,
        ),
        isFalse,
      );

      // 3. Control Center autofocused FocusScope must be protected (true).
      controlCenterScope.requestFocus();
      await tester.pump();
      expect(
        isLocalInteractiveFocusNode(
          context: pageContext,
          remoteKeyFocusNode: tabANode,
        ),
        isTrue,
      );

      // 4. Local TextField must be protected (true).
      textNode.requestFocus();
      await tester.pump();
      expect(
        isLocalInteractiveFocusNode(
          context: pageContext,
          remoteKeyFocusNode: tabANode,
        ),
        isTrue,
      );

      // 5. Local button / menu item must be protected (true).
      buttonNode.requestFocus();
      await tester.pump();
      expect(
        isLocalInteractiveFocusNode(
          context: pageContext,
          remoteKeyFocusNode: tabANode,
        ),
        isTrue,
      );
    });
  });
}
