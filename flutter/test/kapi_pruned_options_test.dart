import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_actions.dart';
import 'package:flutter_hbb/common/widgets/setting_widgets.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/pages/settings_page.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _NoopSink implements MacGestureActionSink {
  @override
  bool isCanvasLocked = false;
  @override
  void setCanvasLocked(bool locked) => isCanvasLocked = locked;
  @override
  bool isBlocked(Offset localPosition) => false;
  @override
  bool isInRemoteRect(Offset localPosition) => true;
  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async => true;
  @override
  Future<void> moveCursorByDelta(Offset delta,
      {required bool isTouchMode}) async {}
  @override
  Future<void> tapMouse(MouseButtons button) async {}
  @override
  Future<void> mouseDown(MouseButtons button) async {}
  @override
  Future<void> mouseUp(MouseButtons button) async {}
  @override
  void sendTrackpadScroll(int dx, int dy) {}
  @override
  void panCanvas(Offset delta) {}
  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) {}
  @override
  void resetCanvas() {}
  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) async {}
  @override
  void triggerHaptic(MacHapticType type) {}
  @override
  void showStatusHint(String? message, {bool transient = true}) {}
}

void main() {
  test('otherDefaultSettings omits conflicting and removed legacy options', () {
    final keys = otherDefaultSettings().map((e) => e.$2).toSet();
    expect(keys, isNot(contains(kOptionLockAfterSessionEnd)));
    expect(keys, isNot(contains(kOptionPrivacyMode)));
    expect(keys, isNot(contains(kOptionTerminalPersistent)));
    expect(keys, isNot(contains(kOptionAllowTerminalClipboardWrite)));
    // Core display/input defaults remain present.
    expect(keys, contains(kOptionViewOnly));
    expect(keys, contains(kOptionDisableAudio));
    expect(keys, contains(kOptionDisableClipboard));
    expect(keys, contains(kOptionI444));
  });

  test('ShortcutModel.currentPlatformCapabilities hides pruned KapiDesk actions',
      () {
    final cap = ShortcutModel.currentPlatformCapabilities();
    expect(cap.includeSwitchSidesShortcut, isFalse);
    expect(cap.includeRecordingShortcut, isFalse);
    expect(cap.includeVoiceCallShortcut, isFalse);
    expect(cap.excludedActions, contains(kShortcutActionToggleLockAfterSessionEnd));
    expect(cap.excludedActions, contains(kShortcutActionToggleChat));

    final groups = filterKeyboardShortcutActionGroupsForPlatform(cap);
    final ids = allActionEntries(groups).map((e) => e.id).toSet();
    expect(ids, isNot(contains(kShortcutActionSwitchSides)));
    expect(ids, isNot(contains(kShortcutActionToggleRecording)));
    expect(ids, isNot(contains(kShortcutActionToggleLockAfterSessionEnd)));
    expect(ids, isNot(contains(kShortcutActionToggleChat)));
    expect(ids, isNot(contains(kShortcutActionToggleVoiceCall)));
    expect(groups.map((g) => g.titleKey), isNot(contains('Chat')));
  });

  testWidgets(
      'MobileAdvancedSettingsContent defaults hide server, P2P, and Android host controls',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MobileAdvancedSettingsContent(forceZh: true),
      ),
    );
    await tester.pumpAndSettle();

    for (final removedKey in const [
      'mobile_adv_server_tile',
      'mobile_adv_proxy_tile',
      'mobile_adv_websocket_tile',
      'mobile_adv_insecure_tls_tile',
      'mobile_adv_disable_udp_tile',
      'mobile_adv_tcp_punch_tile',
      'mobile_adv_udp_punch_tile',
      'mobile_adv_ipv6_punch_tile',
      'mobile_adv_webrtc_tile',
      'mobile_adv_direct_ip_tile',
      'mobile_adv_same_account_connect_tile',
      'mobile_adv_shared_account_connect_tile',
    ]) {
      expect(find.byKey(Key(removedKey)), findsNothing,
          reason: '$removedKey must be hidden by default');
    }
    expect(find.byKey(const Key('mobile_adv_display_tile')), findsOneWidget);
    expect(find.byKey(const Key('mobile_adv_shortcuts_tile')), findsOneWidget);
  });

  testWidgets(
      'showMacActionDrawer omits conflicting/legacy entries and keeps clean controls',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(412, 860);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    var ctrlAltDelCount = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => showMacActionDrawer(
                context: ctx,
                sink: _NoopSink(),
                sessionState: const MacActionDrawerSessionState(
                  peerPlatform: kPeerPlatformWindows,
                  peerVersion: '1.5.3',
                  supportsPrivacyMode: true,
                  isPrivacyModeOn: true,
                  canSendCtrlAltDel: true,
                ),
                onToggleMute: () {},
                onToggleLandscapeHandleSide: () {},
                onSendCtrlAltDel: () => ctrlAltDelCount++,
                configStore: MacGestureConfigStore.instance,
              ),
              child: const Text('open-drawer'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open-drawer'));
    await tester.pumpAndSettle();

    Future<void> tapKey(String key) async {
      final f = find.byKey(ValueKey(key));
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    // Root keeps dedicated privacy banner and concise cards with zero explanatory subtitles.
    expect(find.byKey(const ValueKey('drawer-quick-privacy')), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer-entry-more')), findsOneWidget);
    expect(find.text('触控手势 · 剪贴板'), findsNothing);
    expect(find.text('触控手势 · 聊天 · 录像'), findsNothing);
    expect(find.text('左 / 中 / 右键 · 长按中键四向滚屏'), findsNothing);

    // Display subpage drops legacy showOptions leak.
    await tapKey('drawer-entry-display');
    expect(find.text('编码与高级显示设置'), findsNothing);
    await tapKey('drawer-back-btn');

    // Security subpage keeps only Lock Now + View Only (no duplicate privacy or auto-unlock/auto-lock).
    await tapKey('drawer-entry-security');
    expect(find.byKey(const ValueKey('btn-lock-now')), findsOneWidget);
    expect(find.byKey(const ValueKey('switch-view-only')), findsOneWidget);
    expect(find.byKey(const ValueKey('switch-auto-unlock')), findsNothing);
    expect(find.byKey(const ValueKey('switch-auto-lock')), findsNothing);
    expect(find.byKey(const ValueKey('row-os-password')), findsNothing);
    expect(find.byKey(const ValueKey('btn-unlock-now')), findsNothing);
    expect(find.byKey(const ValueKey('drawer-security-privacy')), findsNothing);
    await tapKey('drawer-back-btn');

    // More subpage drops Chat, Recording, Native Menu, and legacy-UI escape hatch.
    await tapKey('drawer-entry-more');
    expect(find.text('文字聊天'), findsNothing);
    expect(find.text('开始录像'), findsNothing);
    expect(find.text('原生菜单'), findsNothing);
    expect(find.text('统一触屏增强模式（关闭切回原版）'), findsNothing);
    expect(find.text('禁用剪贴板同步'), findsOneWidget);
    await tapKey('drawer-back-btn');

    // Shortcuts subpage drops "更多系统命令" and exposes Ctrl+Alt+Del directly for Windows peers.
    await tapKey('drawer-entry-shortcuts');
    expect(find.text('更多系统命令'), findsNothing);
    final cad = find.text('Ctrl+Alt+Del');
    await tester.ensureVisible(cad);
    await tester.pumpAndSettle();
    await tester.tap(cad);
    await tester.pumpAndSettle();
    expect(ctrlAltDelCount, 1);
  });
}
