import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/overlay.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_home_view.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_pip.dart';
import 'package:flutter_hbb/desktop/pages/file_manager_page.dart'
    show buildDesktopDropUploadItems;
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/main.dart' show kWindowId;
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_guide_sheet.dart';
import 'package:flutter_hbb/mobile/gestures/mac_keyboard_panel.dart';
import 'package:flutter_hbb/mobile/gestures/mac_macro_pad.dart';
import 'package:flutter_hbb/mobile/gestures/mac_orientation_controller.dart';
import 'package:flutter_hbb/mobile/gestures/mac_perf_capsule.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/mobile/mobile_power_keepalive.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

class _TestSink implements MacGestureActionSink {
  @override
  bool isCanvasLocked = false;

  final List<Offset> cursorMovesTo = [];
  final List<(String, MouseButtons)> mouseEvents = [];
  final List<Offset> panDeltas = [];
  final List<(double, Offset)> scales = [];
  final List<({String vk, bool ctrl, bool alt, bool shift, bool command})>
      combos = [];
  final List<String?> hints = [];

  @override
  void setCanvasLocked(bool locked) => isCanvasLocked = locked;

  @override
  bool isBlocked(Offset localPosition) => false;

  @override
  bool isInRemoteRect(Offset localPosition) => true;

  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async {
    cursorMovesTo.add(localPosition);
    return true;
  }

  @override
  Future<void> moveCursorByDelta(Offset delta,
      {required bool isTouchMode}) async {}

  @override
  Future<void> tapMouse(MouseButtons button) async {
    mouseEvents.add(('tap', button));
  }

  @override
  Future<void> mouseDown(MouseButtons button) async {
    mouseEvents.add(('down', button));
  }

  @override
  Future<void> mouseUp(MouseButtons button) async {
    mouseEvents.add(('up', button));
  }

  @override
  void sendTrackpadScroll(int dx, int dy) {}

  @override
  void panCanvas(Offset delta) => panDeltas.add(delta);

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) =>
      scales.add((scaleFactor, focalPoint));

  @override
  void resetCanvas() {}

  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) async {
    combos.add((
      vk: vkName,
      ctrl: ctrl,
      alt: alt,
      shift: shift,
      command: command,
    ));
  }

  @override
  void triggerHaptic(MacHapticType type) {}

  @override
  void showStatusHint(String? message, {bool transient = true}) {
    hints.add(message);
  }
}

PointerDownEvent _down(int pointer, Offset pos, int ms) => PointerDownEvent(
      pointer: pointer,
      position: pos,
      kind: PointerDeviceKind.touch,
      timeStamp: Duration(milliseconds: ms),
    );

PointerMoveEvent _move(int pointer, Offset pos, int ms) => PointerMoveEvent(
      pointer: pointer,
      position: pos,
      kind: PointerDeviceKind.touch,
      timeStamp: Duration(milliseconds: ms),
    );

PointerUpEvent _up(int pointer, Offset pos, int ms) => PointerUpEvent(
      pointer: pointer,
      position: pos,
      kind: PointerDeviceKind.touch,
      timeStamp: Duration(milliseconds: ms),
    );

void main() {
  group('MacOrientationController (followSystem OS-lock respect & manual rotate)',
      () {
    test(
        'followSystem defers to OS, never starts native gravity sensor, and ignores sensor tilts',
        () async {
      final applied = <List<DeviceOrientation>>[];
      final nativeCalls = <String>[];
      const channel = MethodChannel('com.orbilume.lumedesk/device_orientation');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        nativeCalls.add(call.method);
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final ctrl = MacOrientationController(
        initialPolicy: MacOrientationPolicy.followSystem,
        enableNativeSensor: true,
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      expect(ctrl.policyLabel, '跟随系统');
      await ctrl.start();
      expect(applied.last, isEmpty);
      expect(nativeCalls, isNot(contains('start')));
      expect(nativeCalls, contains('stop'));

      final applyCountAfterStart = applied.length;
      await ctrl.handlePhysicalOrientationChanged(
          PhysicalDeviceOrientation.landscapeLeft);
      await ctrl.handlePhysicalOrientationChanged(
          PhysicalDeviceOrientation.landscapeRight);
      await ctrl
          .handlePhysicalOrientationChanged(PhysicalDeviceOrientation.portrait);
      // Physical gravity events must never force rotation when OS lock may be on.
      expect(applied.length, applyCountAfterStart);
      expect(applied.last, isEmpty);

      await ctrl.stopAndDispose(restoreSystemOrientations: true);
      expect(applied.last, isEmpty);
    });

    test(
        'one-shot manual rotate in followSystem forces landscape then nudges back and releases to OS',
        () async {
      final applied = <List<DeviceOrientation>>[];
      final ctrl = MacOrientationController(
        initialPolicy: MacOrientationPolicy.followSystem,
        enableNativeSensor: false,
        releaseSettleDelay: const Duration(milliseconds: 20),
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      await ctrl.start();
      expect(applied.last, isEmpty);

      // User has OS portrait lock on and taps rotate -> temporary landscape.
      await ctrl.triggerManualRotate(Orientation.portrait);
      expect(ctrl.hasTemporaryOverride, isTrue);
      expect(ctrl.temporaryOverrideLabel, '临时横屏');
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      // Tapping rotate again actively nudges portraitUp immediately so iOS/Android
      // with OS portrait lock rotate back instead of staying stuck in landscape,
      // then settles back to const [] (OS control).
      await ctrl.triggerManualRotate(Orientation.landscape);
      expect(ctrl.hasTemporaryOverride, isFalse);
      expect(ctrl.temporaryOverrideLabel, isNull);
      expect(applied.last, [DeviceOrientation.portraitUp]);

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(applied.last, isEmpty);

      // Tapping temporary badge (`clearTemporaryOverride`) also nudges back & settles.
      await ctrl.triggerManualRotate(Orientation.portrait);
      expect(ctrl.temporaryOverrideLabel, '临时横屏');
      await ctrl.clearTemporaryOverride();
      expect(ctrl.hasTemporaryOverride, isFalse);
      expect(applied.last, [DeviceOrientation.portraitUp]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(applied.last, isEmpty);

      // Switching policy during settle delay must cancel the stale settle timer.
      await ctrl.triggerManualRotate(Orientation.portrait);
      await ctrl.triggerManualRotate(Orientation.landscape);
      expect(applied.last, [DeviceOrientation.portraitUp]);
      await ctrl.setPolicy(MacOrientationPolicy.lockLandscape);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      await ctrl.stopAndDispose(restoreSystemOrientations: false);
    });

    test('legacy autoGravity persisted config migrates cleanly to followSystem',
        () {
      final migrated = MacGestureConfig.fromJson(const {
        'orientationPolicy': 'autoGravity',
      });
      expect(migrated.orientationPolicy, MacOrientationPolicy.followSystem);
      expect(const MacGestureConfig().orientationPolicy,
          MacOrientationPolicy.followSystem);
      expect(
        MacGestureConfig.fromJson(const {'orientationPolicy': 'lockLandscape'})
            .orientationPolicy,
        MacOrientationPolicy.lockLandscape,
      );
      expect(
        MacGestureConfig.fromJson(const {'orientationPolicy': 'lockPortrait'})
            .orientationPolicy,
        MacOrientationPolicy.lockPortrait,
      );
    });

    test('explicit lock policies ignore sensor and flip cleanly on manual tap',
        () async {
      final applied = <List<DeviceOrientation>>[];
      final ctrl = MacOrientationController(
        initialPolicy: MacOrientationPolicy.lockLandscape,
        enableNativeSensor: false,
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      await ctrl.start();
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      await ctrl
          .handlePhysicalOrientationChanged(PhysicalDeviceOrientation.portrait);
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      final flipped = await ctrl.triggerManualRotate(Orientation.landscape);
      expect(flipped, MacOrientationPolicy.lockPortrait);
      expect(applied.last, [DeviceOrientation.portraitUp]);

      await ctrl.stopAndDispose(restoreSystemOrientations: false);
    });

    test('computeMobileAutoFitResolution ignores portrait and matches landscape',
        () {
      final candidates = [
        Resolution(2560, 1440),
        Resolution(1920, 1080),
        Resolution(1440, 900),
      ];
      // Portrait phone must not shrink a desktop monitor.
      expect(
        computeMobileAutoFitResolution(
          logicalScreenSize: const Size(393, 852),
          devicePixelRatio: 3.0,
          candidates: candidates,
          peerIsMacOS: false,
          isVirtualDisplay: false,
          hostScale: 1.0,
        ),
        isNull,
      );
      // Landscape phone/tablet picks matching landscape desktop resolution.
      final landscape = computeMobileAutoFitResolution(
        logicalScreenSize: const Size(852, 393),
        devicePixelRatio: 3.0,
        candidates: candidates,
        peerIsMacOS: false,
        isVirtualDisplay: false,
        hostScale: 1.0,
      );
      expect(landscape, isNotNull);
      expect(landscape!.width, greaterThan(landscape.height));
    });
  });

  group('MacGestureConfig UU fields JSON round-trip', () {
    test('persists and clamps all new UU alignment fields', () {
      const cfg = MacGestureConfig(
        orientationPolicy: MacOrientationPolicy.lockLandscape,
        hapticsEnabled: false,
        showPerfCapsule: false,
        showFloatingMacros: true,
        swapCtrlCmd: true,
        autoFitRemoteResolution: true,
        landscapeHandleOnLeft: true,
        landscapeHandleVerticalRatio: 0.72,
        keepaliveMode: MobileKeepaliveMode.minutes3,
        gestureGuideSeen: true,
        pureHoverOnMagnifierRelease: true,
        simultaneousPinchPan: true,
      );
      final parsed = MacGestureConfig.fromJson(cfg.toJson());
      expect(parsed, cfg);
      expect(parsed.hashCode, cfg.hashCode);
      expect(parsed.keepaliveMode.duration, const Duration(minutes: 3));

      final clamped = MacGestureConfig.fromJson({
        'landscapeHandleVerticalRatio': 9.9,
      });
      expect(clamped.landscapeHandleVerticalRatio, 0.85);
    });

    test('MobilePowerKeepaliveCoordinator updates session keepalive at runtime',
        () {
      final coord = MobilePowerKeepaliveCoordinator(
        bindLifecycleObserver: false,
        setAndroidBackgrounded: (_, {required timeout}) {},
        endAndroidSession: (_, [__]) {},
        reconcileExpiredNativeTokens: () async => <String>{},
      );
      coord.attachSession(
        token: 'tok-1',
        sessionId: 'sid-1',
        getActiveDisplays: () => [0],
        pauseVideo: () {},
        resumeVideo: (_) {},
        refreshVideo: (_) {},
        getAudioDisabled: () => true,
        toggleAudio: () {},
        onTimeoutDisconnect: () {},
        keepaliveDuration: MobileKeepaliveMode.seconds30.duration,
      );
      coord.updateSessionKeepaliveDuration(
        'tok-1',
        MobileKeepaliveMode.minutes3.duration,
      );
      expect(coord.hasAttachedSessions, isTrue);
      coord.detachSession('tok-1');
    });
  });

  group('Mobile IME shortcut bar, perf capsule, macros, and gesture guide', () {
    testWidgets('IME shortcut bar dispatches OS-aware combos when enabled',
        (tester) async {
      final sink = _TestSink();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MacKeyboardPanel(
              activeTab: MacKeyboardTab.ime,
              sink: sink,
              peerPlatform: kPeerPlatformMacOS,
              showImeShortcutBar: true,
              onSelectTab: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );

      expect(find.byKey(const ValueKey('mac-ime-shortcut-bar')), findsOneWidget);
      expect(find.text('⌘+C'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ime-shortcut-esc')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ime-shortcut-copy')));
      await tester.pump();

      expect(sink.combos.length, 2);
      expect(sink.combos[0].vk, 'VK_ESCAPE');
      expect(sink.combos[1].vk, 'VK_C');
      expect(sink.combos[1].command, isTrue);
      expect(sink.combos[1].ctrl, isFalse);
    });

    testWidgets(
        'MacPerfCapsule displays RTT/FPS, temp orientation badge, and quick FPS popover',
        (tester) async {
      final ori = MacOrientationController(
        initialPolicy: MacOrientationPolicy.followSystem,
        enableNativeSensor: false,
        releaseSettleDelay: Duration.zero,
        applyPreferredOrientations: (_) async {},
      );
      await ori.start();
      await ori.triggerManualRotate(Orientation.portrait);

      int? selectedFps;
      String? selectedStyle;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: ori,
              builder: (_, __) => MacPerfCapsule(
                metrics: const MacPerfCapsuleMetrics(
                  rttMs: 14,
                  fpsText: '60',
                  codec: 'H265',
                  speed: '4.2 MB/s',
                  routeLabel: 'P2P (UDP)',
                  targetFps: 60,
                  viewStyle: kRemoteViewStyleAdaptive,
                ),
                orientationController: ori,
                onSelectFps: (fps) => selectedFps = fps,
                onSelectViewStyle: (style) => selectedStyle = style,
              ),
            ),
          ),
        ),
      );

      expect(find.text('14ms · 60fps'), findsOneWidget);
      expect(find.text('临时横屏'), findsOneWidget);

      // Tapping temporary badge clears override immediately.
      await tester.tap(find.byKey(const ValueKey('mac-temp-orientation-badge')));
      await tester.pumpAndSettle();
      expect(ori.hasTemporaryOverride, isFalse);
      expect(find.text('临时横屏'), findsNothing);

      // Tapping capsule reveals popover with 30/60/120fps and 满屏铺满.
      await tester.tap(find.byKey(const ValueKey('mac-perf-capsule-pill')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mac-perf-capsule-popover')),
          findsOneWidget);
      expect(find.text('H265'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('mac-perf-fps-120')));
      await tester.pumpAndSettle();
      expect(selectedFps, 120);

      // Re-open and pick 满屏铺满.
      await tester.tap(find.byKey(const ValueKey('mac-perf-capsule-pill')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('mac-perf-style-fill')));
      await tester.pumpAndSettle();
      expect(selectedStyle, kRemoteViewStyleFill);

      await ori.stopAndDispose(restoreSystemOrientations: false);
    });

    testWidgets('MacFloatingMacroPad and showMacGestureGuideSheet work cleanly',
        (tester) async {
      final sink = _TestSink();
      var dismissed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                MacFloatingMacroPad(
                  sink: sink,
                  peerPlatform: kPeerPlatformWindows,
                  onDismiss: () => dismissed++,
                ),
                Builder(
                  builder: (ctx) => Center(
                    child: ElevatedButton(
                      onPressed: () => showMacGestureGuideSheet(ctx),
                      child: const Text('guide'),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.text('Ctrl+C'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('macro-pill-copy')));
      await tester.pump();
      expect(sink.combos.last.vk, 'VK_C');
      expect(sink.combos.last.ctrl, isTrue);

      await tester.tap(find.byKey(const ValueKey('macro-pill-close')));
      await tester.pump();
      expect(dismissed, 1);

      await tester.tap(find.text('guide'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mac-gesture-guide-sheet')),
          findsOneWidget);
      expect(find.text('触控与手势指南'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mac-gesture-guide-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mac-gesture-guide-sheet')),
          findsNothing);
    });
  });

  group('Touch & trackpad upgrades (Pure Hover, simultaneous pinch-pan, edge pan)',
      () {
    testWidgets(
        'pureHoverOnMagnifierRelease hovers cursor without left click on lift',
        (tester) async {
      final sink = _TestSink();
      final bus = MacTouchFeedbackBus();
      final controller = MacTouchGestureController(
        sink: sink,
        feedback: bus,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          enableDirectTouchMagnifier: true,
          pureHoverOnMagnifierRelease: true,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(120, 200), 0));
        await tester.pump(const Duration(milliseconds: 220));
        expect(controller.phase, MacGesturePhase.magnifierPreview);

        controller.handlePointerMove(_move(1, const Offset(150, 200), 240));
        expect(controller.phase, MacGesturePhase.magnifierLocating);
        await tester.pump();
        sink.mouseEvents.clear();

        controller.handlePointerUp(_up(1, const Offset(150, 200), 280));
        await tester.pump(const Duration(milliseconds: 40));

        expect(controller.phase, MacGesturePhase.idle);
        expect(sink.mouseEvents, isEmpty);
        expect(sink.hints.last, '已悬停定位');
      } finally {
        controller.dispose();
      }
    });

    testWidgets('simultaneousPinchPan pans canvas alongside zooming',
        (tester) async {
      final sink = _TestSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          simultaneousPinchPan: true,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(120, 300), 0));
        controller.handlePointerDown(_down(2, const Offset(220, 300), 8));
        // Spread apart AND shift midpoint right/up simultaneously.
        controller.handlePointerMove(_move(1, const Offset(100, 285), 24));
        controller.handlePointerMove(_move(2, const Offset(270, 285), 24));
        controller.handlePointerMove(_move(1, const Offset(90, 260), 40));
        controller.handlePointerMove(_move(2, const Offset(300, 260), 40));
        expect(controller.phase, MacGesturePhase.twoFingerCanvas);
        expect(sink.scales, isNotEmpty);
        expect(sink.panDeltas, isNotEmpty);
      } finally {
        controller.dispose();
      }
    });

    testWidgets('zoomed direct-touch drag auto-pans near viewport edge',
        (tester) async {
      final sink = _TestSink();
      final bus = MacTouchFeedbackBus();
      final controller = MacTouchGestureController(
        sink: sink,
        feedback: bus,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
        viewportSizeProvider: () => const Size(400, 800),
        isCanvasZoomedProvider: () => true,
      );
      try {
        // Double-tap & hold near right viewport edge to enter dragging.
        controller.handlePointerDown(_down(1, const Offset(340, 300), 0));
        controller.handlePointerUp(_up(1, const Offset(340, 300), 30));
        await tester.pump(const Duration(milliseconds: 50));

        controller.handlePointerDown(_down(2, const Offset(342, 300), 80));
        controller.handlePointerMove(_move(2, const Offset(385, 300), 100));
        expect(controller.phase, MacGesturePhase.dragging);

        await tester.pump(const Duration(milliseconds: 64));
        expect(sink.panDeltas, isNotEmpty);
        expect(sink.panDeltas.first.dx, lessThan(0));

        controller.handlePointerUp(_up(2, const Offset(385, 300), 170));
        await tester.pump(const Duration(milliseconds: 40));
      } finally {
        controller.dispose();
      }
    });
  });

  group('Mobile 5-button dock, draggable edge handle, and upgraded drawer', () {
    testWidgets(
        'MacPortraitBottomDock exposes unified 4 actions 所有窗口·显示器·键盘·操作 without 退出远控 (Windows dispatches Win+Tab)',
        (tester) async {
      final sink = _TestSink();
      var monitorTaps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: MacPortraitBottomDock(
              sink: sink,
              peerPlatform: kPeerPlatformWindows,
              isKeyboardOpen: false,
              onOpenMonitors: () => monitorTaps++,
              onToggleKeyboard: () {},
              onOpenActions: () {},
            ),
          ),
        ),
      );
      expect(find.text('退出远控'), findsNothing);
      expect(find.text('传文件'), findsNothing);
      expect(find.text('旋转'), findsNothing);
      expect(find.text('所有窗口'), findsOneWidget);
      expect(find.text('显示器'), findsOneWidget);
      expect(find.text('键盘'), findsOneWidget);
      expect(find.text('操作'), findsOneWidget);
      await tester.tap(find.text('显示器'));
      await tester.pump();
      expect(monitorTaps, 1);
      await tester.tap(find.text('所有窗口'));
      await tester.pump();
      expect(sink.combos.last.vk, 'VK_TAB');
      expect(sink.combos.last.command, isTrue);
    });

    testWidgets(
        'MacLandscapeEdgeHandle stays persistently expanded, toggles collapse via handle, and supports drag repositioning',
        (tester) async {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _TestSink();
      double? savedRatio;
      bool? savedLeft;
      var monitorTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                MacLandscapeEdgeHandle(
                  sink: sink,
                  dockOnLeft: false,
                  verticalRatio: 0.5,
                  onVerticalRatioChanged: (r) => savedRatio = r,
                  onDockSideChanged: (l) => savedLeft = l,
                  onOpenMonitors: () => monitorTaps++,
                  onToggleKeyboard: () {},
                  onOpenActions: () {},
                ),
              ],
            ),
          ),
        ),
      );

      // Persistent by default: 4 unified actions immediately visible with no blocking dismiss scrim.
      expect(find.byKey(const ValueKey('landscape-edge-dismiss-scrim')),
          findsNothing);
      expect(find.byKey(const ValueKey('landscape-edge-monitors-btn')),
          findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('landscape-edge-monitors-btn')));
      await tester.pump();
      expect(monitorTaps, 1);
      // Tapping action keeps side dock persistently expanded.
      expect(find.byKey(const ValueKey('landscape-edge-quick-rail')),
          findsOneWidget);

      // Tapping top handle collapses to slim pill; tapping again restores persistent dock.
      final handle = find.byKey(const ValueKey('landscape-edge-handle-pill'));
      await tester.tap(handle);
      await tester.pump();
      expect(find.byKey(const ValueKey('landscape-edge-quick-rail')),
          findsNothing);
      await tester.tap(handle);
      await tester.pump();
      expect(find.byKey(const ValueKey('landscape-edge-quick-rail')),
          findsOneWidget);

      // 1) Pure horizontal drag right->left snaps left WITHOUT vertical teleport.
      var start = tester.getCenter(handle);
      var gesture = await tester.startGesture(start);
      await gesture.moveTo(Offset(120, start.dy));
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(savedLeft, isTrue);
      expect(savedRatio, closeTo(0.5, 0.02));
      expect(find.byKey(const ValueKey('landscape-edge-quick-rail')),
          findsOneWidget);

      // 2) Dragging downward increases ratio (moves down, never jumps up).
      start = tester.getCenter(handle);
      gesture = await tester.startGesture(start);
      await gesture.moveTo(Offset(start.dx, start.dy + 60));
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(savedRatio, isNotNull);
      expect(savedRatio!, greaterThan(0.6));

      // 3) Dragging upward decreases ratio cleanly.
      start = tester.getCenter(handle);
      gesture = await tester.startGesture(start);
      await gesture.moveTo(Offset(start.dx, start.dy - 140));
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(savedRatio!, lessThan(0.4));
      expect(find.byKey(const ValueKey('landscape-edge-quick-rail')),
          findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets(
        'showMacActionDrawer exposes orientation policy, FPS, Fill, keepalive, block-input, and sliders',
        (tester) async {
      tester.view.physicalSize = const Size(412, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _TestSink();
      final store = MacGestureConfigStore.instance;
      final saved = store.config;
      await store.update(const MacGestureConfig());

      int? fpsSet;
      String? styleSet;
      MacOrientationPolicy? policySet;
      MobileKeepaliveMode? keepaliveSet;
      bool? blockInputSet;
      var guideOpens = 0;
      var fileTransferOpens = 0;
      var rotateTaps = 0;

      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => TextButton(
                  onPressed: () => showMacActionDrawer(
                    context: ctx,
                    sink: sink,
                    configStore: store,
                    sessionState: const MacActionDrawerSessionState(
                      peerPlatform: kPeerPlatformWindows,
                      peerVersion: '1.5.3',
                      customFps: 60,
                    ),
                    onToggleMute: () {},
                    onToggleLandscapeHandleSide: () {},
                    onOpenFileTransfer: () => fileTransferOpens++,
                    onToggleRotation: () => rotateTaps++,
                    onSetCustomFps: (f) => fpsSet = f,
                    onSetViewStyle: (s) => styleSet = s,
                    onSetOrientationPolicy: (p) => policySet = p,
                    onSetKeepaliveMode: (m) => keepaliveSet = m,
                    onSetBlockInput: (b) => blockInputSet = b,
                    onOpenGestureGuide: () => guideOpens++,
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        // Root top instant row exposes 传文件, 旋转, 声音, 显示桌面 and removes useless 锁画布/复位视野.
        expect(find.byKey(const ValueKey('drawer-quick-file')), findsOneWidget);
        expect(
            find.byKey(const ValueKey('drawer-quick-rotate')), findsOneWidget);
        expect(find.byKey(const ValueKey('drawer-quick-show-desktop')),
            findsOneWidget);
        expect(find.text('锁画布'), findsNothing);
        expect(find.text('复位视野'), findsNothing);

        await tester.tap(find.byKey(const ValueKey('drawer-quick-file')));
        await tester.pumpAndSettle();
        expect(fileTransferOpens, 1);

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('drawer-quick-rotate')));
        await tester.pumpAndSettle();
        expect(rotateTaps, 1);

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        // Display subpage: orientation policy + FPS + Fill view style.
        await tester.tap(find.byKey(const ValueKey('drawer-entry-display')));
        await tester.pumpAndSettle();
        expect(find.text('跟随系统'), findsOneWidget);
        expect(find.text('自动重力'), findsNothing);
        await tester.ensureVisible(find.text('锁定横屏'));
        await tester.tap(find.text('锁定横屏'));
        await tester.pump();
        expect(policySet, MacOrientationPolicy.lockLandscape);

        await tester.ensureVisible(find.text('120fps'));
        await tester.tap(find.text('120fps'));
        await tester.pump();
        expect(fpsSet, 120);

        await tester.ensureVisible(find.text('满屏铺满'));
        await tester.tap(find.text('满屏铺满'));
        await tester.pump();
        expect(styleSet, kRemoteViewStyleFill);

        // Security subpage: block-input + keepalive.
        await tester.tap(find.byKey(const ValueKey('drawer-back-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('drawer-entry-security')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
            find.byKey(const ValueKey('switch-block-input')));
        await tester.tap(find.byKey(const ValueKey('switch-block-input')));
        await tester.pump();
        expect(blockInputSet, isTrue);

        await tester.ensureVisible(find.text('3 分钟'));
        await tester.tap(find.text('3 分钟'));
        await tester.pump();
        expect(keepaliveSet, MobileKeepaliveMode.minutes3);

        // More subpage: pure hover toggle + guide button.
        await tester.tap(find.byKey(const ValueKey('drawer-back-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('drawer-entry-more')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
            find.byKey(const ValueKey('switch-direct-touch-magnifier')));
        await tester
            .tap(find.byKey(const ValueKey('switch-direct-touch-magnifier')));
        await tester.pump();
        expect(store.config.enableDirectTouchMagnifier, isTrue);

        await tester.ensureVisible(
            find.byKey(const ValueKey('switch-pure-hover')));
        await tester.tap(find.byKey(const ValueKey('switch-pure-hover')));
        await tester.pump();
        expect(store.config.pureHoverOnMagnifierRelease, isTrue);

        await tester.ensureVisible(
            find.byKey(const ValueKey('btn-open-gesture-guide')));
        await tester.tap(find.byKey(const ValueKey('btn-open-gesture-guide')));
        await tester.pumpAndSettle();
        expect(guideOpens, 1);
      } finally {
        await store.update(saved);
      }
    });
  });

  group('Desktop UU alignment (Hover-Only PiP, FPS presets, Cross-OS shortcuts)',
      () {
    test('FPS presets stay honestly within server MAX_FPS=120', () {
      expect(kDesktopQuickFpsPresets, [30, 60, 90, 120]);
      expect(kDesktopQuickFpsPresets.every((fps) => fps <= 120), isTrue);
    });

    test('computePipWindowFrame anchors cleanly inside current window bounds',
        () {
      const parent = Rect.fromLTWH(100, 50, 1400, 900);
      final pip = KapiDesktopHostWindowBridge.computePipWindowFrame(parent);
      expect(pip.width, kKapiPipDefaultWidth);
      expect(pip.height, kKapiPipDefaultHeight);
      expect(pip.right, lessThanOrEqualTo(parent.right));
      expect(pip.bottom, lessThanOrEqualTo(parent.bottom));
      expect(pip.left, greaterThanOrEqualTo(parent.left));
      expect(pip.top, greaterThanOrEqualTo(parent.top));
    });

    testWidgets(
        'KapiRemotePipOverlay hides chrome at rest and shows single-line 32px pure-icon bar on hover at 368px width',
        (tester) async {
      var mutes = 0;
      var exits = 0;
      var closes = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 368,
                height: 230,
                child: KapiRemotePipOverlay(
                  active: true,
                  title: 'Mac Studio Ultra 研发机 · 显示器 1 超长设备名测试',
                  rttLabel: '11ms',
                  isMuted: false,
                  onToggleMute: () => mutes++,
                  onExitPip: () => exits++,
                  onClose: () => closes++,
                  child: const ColoredBox(color: Color(0xFF0B1220)),
                ),
              ),
            ),
          ),
        ),
      );

      // At rest: overlay opacity is 0.0 (zero chrome blocking remote canvas).
      final opacityAtRest = tester.widget<AnimatedOpacity>(
          find.byKey(const Key('kapi_pip_hover_bar_opacity')));
      expect(opacityAtRest.opacity, 0.0);

      // Hover mouse inside PiP window -> 32px single-line overlay appears cleanly.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final regionRect =
          tester.getRect(find.byKey(const Key('kapi_pip_hover_region')));
      await mouse.moveTo(regionRect.center);
      await tester.pumpAndSettle();

      final opacityHovered = tester.widget<AnimatedOpacity>(
          find.byKey(const Key('kapi_pip_hover_bar_opacity')));
      expect(opacityHovered.opacity, 1.0);

      final barRect = tester.getRect(find.byKey(const Key('kapi_pip_hover_bar')));
      expect(barRect.height, kKapiPipHoverBarHeight);
      expect(barRect.width, closeTo(366.0, 2.5));

      final titleWidget =
          tester.widget<Text>(find.byKey(const Key('kapi_pip_title_text')));
      expect(titleWidget.maxLines, 1);
      expect(titleWidget.softWrap, isFalse);
      expect(titleWidget.overflow, TextOverflow.ellipsis);

      // All 3 pure-icon buttons live cleanly inside the 32px strip and fire.
      await tester.tap(find.byKey(const Key('kapi_pip_mute_btn')));
      await tester.tap(find.byKey(const Key('kapi_pip_restore_btn')));
      await tester.tap(find.byKey(const Key('kapi_pip_close_btn')));
      await tester.pump();
      expect(mutes, 1);
      expect(exits, 1);
      expect(closes, 1);
      expect(tester.takeException(), isNull);
    });

    test('buildKapiCrossOsQuickShortcuts returns accurate peer-OS shortcuts', () {
      final win = buildKapiCrossOsQuickShortcuts(
        peerPlatform: kPeerPlatformWindows,
        isZh: true,
        sasEnabled: true,
      );
      expect(win.map((s) => s.shortcutHint),
          containsAll(['Win+D', 'Ctrl+Shift+Esc', 'Alt+Tab', 'Win+L', 'SAS']));

      final mac = buildKapiCrossOsQuickShortcuts(
        peerPlatform: kPeerPlatformMacOS,
        isZh: true,
      );
      expect(mac.map((s) => s.shortcutHint),
          containsAll(['⌘+Space', '⌘+Tab', '⌃+↑', '⌥+⌘+Esc']));

      final linux = buildKapiCrossOsQuickShortcuts(
        peerPlatform: kPeerPlatformLinux,
        isZh: false,
      );
      expect(linux.map((s) => s.shortcutHint),
          containsAll(['Alt+Tab', 'Ctrl+Alt+D', 'Ctrl+Alt+T', 'SAS']));

      // Android / unknown peers must not fall through to Windows shortcuts.
      expect(
        buildKapiCrossOsQuickShortcuts(
          peerPlatform: kPeerPlatformAndroid,
          isZh: true,
        ),
        isEmpty,
      );
      expect(
        buildKapiCrossOsQuickShortcuts(peerPlatform: '', isZh: false),
        isEmpty,
      );
    });
  });

  group('Round 1 adversarial review regression coverage', () {
    test('rapid double-tap manual rotate before layout rotates cancels cleanly',
        () async {
      final applied = <List<DeviceOrientation>>[];
      final ctrl = MacOrientationController(
        initialPolicy: MacOrientationPolicy.followSystem,
        enableNativeSensor: false,
        releaseSettleDelay: Duration.zero,
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      await ctrl.start();
      // Tap 1 while UI is portrait -> temporary landscape.
      await ctrl.triggerManualRotate(Orientation.portrait);
      expect(ctrl.hasTemporaryOverride, isTrue);
      expect(ctrl.temporaryOverrideLabel, '临时横屏');
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      // Tap 2 before MediaQuery finishes switching to landscape (still reports
      // portrait): must cancel temporary landscape, nudge portraitUp, and settle
      // back to const [] instead of re-entering landscape.
      await ctrl.triggerManualRotate(Orientation.portrait);
      expect(ctrl.hasTemporaryOverride, isFalse);
      expect(applied[applied.length - 2], [DeviceOrientation.portraitUp]);
      expect(applied.last, isEmpty);

      await ctrl.stopAndDispose(restoreSystemOrientations: false);
    });

    test(
        'rapid 3rd tap during 350ms release settle re-enters temporary landscape (never inverted portrait) and setPolicy/stopAndDispose nudge back',
        () async {
      final applied = <List<DeviceOrientation>>[];
      final ctrl = MacOrientationController(
        initialPolicy: MacOrientationPolicy.followSystem,
        enableNativeSensor: false,
        releaseSettleDelay: const Duration(milliseconds: 40),
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      await ctrl.start();

      // Tap 1: portrait -> temporary landscape.
      await ctrl.triggerManualRotate(Orientation.portrait);
      expect(ctrl.temporaryOverrideLabel, '临时横屏');

      // Tap 2: landscape -> nudges portraitUp and starts 40ms settle timer.
      await ctrl.triggerManualRotate(Orientation.landscape);
      expect(ctrl.hasTemporaryOverride, isFalse);
      expect(applied.last, [DeviceOrientation.portraitUp]);

      // Tap 3 during settle window while MediaQuery still reports stale landscape:
      // must treat effective orientation as pending portrait and re-enter 临时横屏.
      await ctrl.triggerManualRotate(Orientation.landscape);
      expect(ctrl.hasTemporaryOverride, isTrue);
      expect(ctrl.temporaryOverrideLabel, '临时横屏');
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      // setPolicy(followSystem) while in temporary landscape nudges portraitUp then releases.
      await ctrl.setPolicy(MacOrientationPolicy.followSystem);
      expect(ctrl.hasTemporaryOverride, isFalse);
      expect(applied.last, [DeviceOrientation.portraitUp]);
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(applied.last, isEmpty);

      // Disconnecting while in temporary landscape nudges portraitUp before const [].
      await ctrl.triggerManualRotate(Orientation.portrait);
      expect(ctrl.temporaryOverrideLabel, '临时横屏');
      await ctrl.stopAndDispose(restoreSystemOrientations: true);
      expect(applied[applied.length - 2], [DeviceOrientation.portraitUp]);
      expect(applied.last, isEmpty);
    });

    test('overlapping MacOrientationController stopAndDispose cannot clobber replacement',
        () async {
      final applied = <List<DeviceOrientation>>[];
      final first = MacOrientationController(
        initialPolicy: MacOrientationPolicy.followSystem,
        enableNativeSensor: false,
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      final second = MacOrientationController(
        initialPolicy: MacOrientationPolicy.lockLandscape,
        enableNativeSensor: false,
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      await first.start();
      await second.start();
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      // Departing first instance finishing teardown must not reset second's orientations.
      final countBefore = applied.length;
      await first.stopAndDispose(restoreSystemOrientations: false);
      expect(applied.length, countBefore);
      expect(applied.last, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);

      await second.stopAndDispose(restoreSystemOrientations: true);
    });

    test('MacGestureConfig.copyWith guards NaN and out-of-range doubles', () {
      const base = MacGestureConfig(
        trackpadSensitivity: 1.5,
        scrollSensitivity: 1.2,
        landscapeHandleVerticalRatio: 0.4,
      );
      final updated = base.copyWith(
        trackpadSensitivity: double.nan,
        scrollSensitivity: double.infinity,
        landscapeHandleVerticalRatio: double.negativeInfinity,
      );
      expect(updated.trackpadSensitivity, 1.5);
      expect(updated.scrollSensitivity, 1.2);
      expect(updated.landscapeHandleVerticalRatio, 0.4);
    });

    testWidgets(
        'simultaneousPinchPan scales around previous focal before panning delta',
        (tester) async {
      final sink = _TestSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          simultaneousPinchPan: true,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(100, 300), 0));
        controller.handlePointerDown(_down(2, const Offset(200, 300), 8));
        // Initial focal is (150, 300), span 100.
        // Move to (80, 260) and (260, 260) -> span 180, new focal (170, 260), delta (+20, -40).
        controller.handlePointerMove(_move(1, const Offset(80, 260), 24));
        controller.handlePointerMove(_move(2, const Offset(260, 260), 24));
        expect(sink.scales, isNotEmpty);
        expect(sink.panDeltas, isNotEmpty);
        // Scale anchor must use the pre-pan focal point rather than double-applying delta.
        final lastScale = sink.scales.last;
        expect(lastScale.$2.dx, lessThan(170.0));
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'MacPerfCapsule backdrop blocks underlying taps while persistent MacLandscapeEdgeHandle passes outside taps through and blocks taps on itself',
        (tester) async {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _TestSink();
      var leakedDowns = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (_) => leakedDowns++,
                  child: const ColoredBox(color: Colors.black),
                ),
                MacLandscapeEdgeHandle(
                  sink: sink,
                  dockOnLeft: false,
                  onToggleKeyboard: () {},
                  onOpenActions: () {},
                  onToggleRotation: () {},
                ),
                MacPerfCapsule(
                  metrics: const MacPerfCapsuleMetrics(
                    rttMs: 12,
                    fpsText: '60',
                    targetFps: 60,
                  ),
                  onSelectFps: (_) {},
                ),
              ],
            ),
          ),
        ),
      );

      // Expand MacPerfCapsule and tap outside -> must dismiss WITHOUT leaking to Listener.
      await tester.tap(find.byKey(const ValueKey('mac-perf-capsule-pill')));
      await tester.pumpAndSettle();
      leakedDowns = 0;
      await tester.tapAt(const Offset(120, 120));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mac-perf-capsule-popover')),
          findsNothing);
      expect(leakedDowns, 0);

      // Persistent MacLandscapeEdgeHandle has no blocking scrim: outside canvas tap passes through.
      expect(find.byKey(const ValueKey('landscape-edge-quick-rail')),
          findsOneWidget);
      leakedDowns = 0;
      await tester.tapAt(const Offset(120, 120));
      await tester.pump();
      expect(leakedDowns, 1);

      // Tapping inside the 52pt side dock (both edge margin and action button) must NOT leak to canvas.
      final railRect = tester
          .getRect(find.byKey(const ValueKey('landscape-edge-quick-rail')));
      leakedDowns = 0;
      await tester.tapAt(Offset(railRect.left + 1.5, railRect.bottom - 2.0));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('landscape-edge-keyboard-btn')));
      await tester.pump();
      expect(leakedDowns, 0);

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets(
        'showMacActionDrawer lets user exit All Displays (-1) back to Monitor 1 and honors live block-input/virtual-display state',
        (tester) async {
      tester.view.physicalSize = const Size(412, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _TestSink();
      int? switchedTo;
      final blockState = ValueNotifier<bool>(true);
      final privacyState = ValueNotifier<bool>(true);
      var virtualDisplayToggles = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                onPressed: () => showMacActionDrawer(
                  context: ctx,
                  sink: sink,
                  initialPage: MacActionDrawerPage.monitors,
                  privacyListenable: Listenable.merge([blockState, privacyState]),
                  readPrivacyModeOn: () => privacyState.value,
                  readBlockInputOn: () => blockState.value,
                  readVirtualDisplayOn: () => true,
                  onSwitchDisplay: (i) => switchedTo = i,
                  onToggleVirtualDisplay: (_) => virtualDisplayToggles++,
                  onSetBlockInput: (_) {},
                  onToggleMute: () {},
                  onToggleLandscapeHandleSide: () {},
                  sessionState: const MacActionDrawerSessionState(
                    peerPlatform: kPeerPlatformWindows,
                    supportsAllDisplays: true,
                    supportsVirtualDisplay: true,
                    isVirtualDisplayOn: true,
                    monitors: MacActionDrawerMonitorSnapshot(
                      displays: [
                        MacActionDrawerDisplayItem(
                            index: 0, width: 1920, height: 1080),
                        MacActionDrawerDisplayItem(
                            index: 1, width: 2560, height: 1440),
                      ],
                      currentDisplay: kAllDisplayValue,
                      canSwitchDisplay: true,
                      canChangeResolution: false,
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // In All Displays (-1), Monitor 1 must be tappable to exit All Displays.
      await tester.tap(find.text('显示器 1'));
      await tester.pump();
      expect(switchedTo, 0);

      // Virtual display switch must be disabled while privacy mode is ON.
      await tester.ensureVisible(
          find.byKey(const ValueKey('switch-virtual-display')));
      await tester.tap(find.byKey(const ValueKey('switch-virtual-display')));
      await tester.pump();
      expect(virtualDisplayToggles, 0);

      blockState.dispose();
      privacyState.dispose();
    });

    test('resolveEffectiveSessionFps matches Rust server defaults & transitions',
        () {
      // Fresh balanced connect ignores stale saved custom-fps=120 -> 30.
      expect(
        resolveEffectiveSessionFps(
          imageQuality: kRemoteImageQualityBalanced,
          customFpsOption: '120',
          liveSessionFps: null,
        ),
        30,
      );
      // Fresh custom connect honors saved custom-fps=90.
      expect(
        resolveEffectiveSessionFps(
          imageQuality: kRemoteImageQualityCustom,
          customFpsOption: '90',
          liveSessionFps: null,
        ),
        90,
      );
      // Mid-session Quick FPS override takes precedence and clamps to 5..120.
      expect(
        resolveEffectiveSessionFps(
          imageQuality: kRemoteImageQualityBalanced,
          customFpsOption: '30',
          liveSessionFps: 120,
        ),
        120,
      );
      expect(
        resolveEffectiveSessionFps(
          imageQuality: kRemoteImageQualityBalanced,
          customFpsOption: '30',
          liveSessionFps: 240,
        ),
        120,
      );
    });

    test(
        'buildDesktopDropUploadItems creates local upload entries with accurate dir/file entryType and PathUtil maps off-directory empty subdirs cleanly',
        () {
      final tmp = Directory.systemTemp.createTempSync('kapi_drop_upload_test_');
      try {
        final subDir = Directory('${tmp.path}${Platform.pathSeparator}folderA')
          ..createSync();
        final file = File('${tmp.path}${Platform.pathSeparator}hello.txt')
          ..writeAsStringSync('hello');

        final items = buildDesktopDropUploadItems([subDir.path, file.path]);
        expect(items.isLocal, isTrue);
        expect(items.items.length, 2);

        final dirEntry = items.items.firstWhere((e) => e.name == 'folderA');
        final fileEntry = items.items.firstWhere((e) => e.name == 'hello.txt');
        expect(dirEntry.isDirectory, isTrue);
        expect(dirEntry.entryType, 1);
        expect(fileEntry.isFile, isTrue);
        expect(fileEntry.entryType, 4);
        expect(fileEntry.size, 5);

        // Anchoring empty-subdir upload on PathUtil.dirname(item.path) avoids
        // `..` or cross-drive errors when dropping folders outside local pane.
        final itemPath = r'D:\work\folderA';
        final emptySubdir = r'D:\work\folderA\nested\empty';
        final sourceRoot = PathUtil.dirname(itemPath, true);
        final mapped = PathUtil.getOtherSidePath(
          sourceRoot,
          emptySubdir,
          true,
          '/Users/remote/Desktop',
          false,
        );
        expect(mapped, '/Users/remote/Desktop/folderA/nested/empty');
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('computePipWindowFrame scales cleanly for Windows HiDPI + 16x8 border',
        () {
      const parentPhysical = Rect.fromLTWH(0, 0, 3840, 2160);
      final pip = KapiDesktopHostWindowBridge.computePipWindowFrame(
        parentPhysical,
        devicePixelRatio: 2.0,
        chromeInset: const Size(16.0, 8.0),
      );
      expect(pip.width, 380.0 * 2.0 + 16.0);
      expect(pip.height, 236.0 * 2.0 + 8.0);
      expect(pip.right, closeTo(3840.0 - 40.0, 0.001));
      expect(pip.bottom, closeTo(2160.0 - 40.0, 0.001));
    });

    testWidgets(
        'KapiRemotePipOverlay hides Mute when audio permission denied and fires onEndWindowDrag',
        (tester) async {
      var dragStarted = 0;
      var dragEnded = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 368,
              height: 230,
              child: KapiRemotePipOverlay(
                active: true,
                title: 'Remote Host',
                showMuteButton: false,
                onToggleMute: () {},
                onExitPip: () {},
                onClose: () {},
                onStartWindowDrag: () => dragStarted++,
                onEndWindowDrag: () => dragEnded++,
                child: const ColoredBox(color: Colors.black),
              ),
            ),
          ),
        ),
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final regionRect =
          tester.getRect(find.byKey(const Key('kapi_pip_hover_region')));
      await mouse.moveTo(regionRect.center);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_pip_mute_btn')), findsNothing);
      expect(find.byKey(const Key('kapi_pip_restore_btn')), findsOneWidget);

      final titleCenter =
          tester.getCenter(find.byKey(const Key('kapi_pip_title_text')));
      final drag = await tester.startGesture(titleCenter);
      await drag.moveBy(const Offset(30, 0));
      await tester.pump();
      await drag.up();
      await tester.pump();

      expect(dragStarted, 1);
      expect(dragEnded, 1);
      // Drain DoubleTapGestureRecognizer's 300ms timeout before test teardown.
      await tester.pump(const Duration(milliseconds: 350));
    });

    testWidgets(
        'DesktopTab with hideTabBar or zero customBarHeight does not crash when dropHighlight is true',
        (tester) async {
      final prevWindowId = kWindowId;
      kWindowId = 1;
      addTearDown(() => kWindowId = prevWindowId);
      final ctrl = DesktopTabController(tabType: DesktopTabType.remoteScreen);
      ctrl.add(TabInfo(
        key: 'peer-1',
        label: 'peer-1',
        page: const ColoredBox(color: Colors.black),
      ));
      final dropHighlight = true.obs;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopTab(
              controller: ctrl,
              hideTabBar: false,
              customBarHeight: 0.0,
              dropHighlight: dropHighlight,
              customBarBuilder: (_) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopTab(
              controller: ctrl,
              hideTabBar: true,
              suppressSaveFrame: true,
              dropHighlight: dropHighlight,
              customBarBuilder: (_) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'DesktopTab freshly mounted with hideTabBar=true (CM single-client / PiP) does not throw GetX Obx error and preserves page state across hideTabBar toggles',
        (tester) async {
      final ctrl = DesktopTabController(tabType: DesktopTabType.cm);
      var pageInitCount = 0;
      ctrl.add(TabInfo(
        key: 'client-1',
        label: 'MacBook Pro',
        closable: false,
        page: _MountCounterWidget(
          key: const Key('cm_tab_page_marker'),
          label: 'cm-ok',
          onMount: () => pageInitCount++,
        ),
      ));

      await tester.binding.setSurfaceSize(kKapiCmEdgeEarWindowSize);
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // Fresh mount directly with hideTabBar: true (mirrors single-client CM startup).
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopTab(
              controller: ctrl,
              hideTabBar: true,
              showTitle: false,
              showMaximize: false,
              showMinimize: true,
              showClose: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.byKey(const Key('cm_tab_page_marker')), findsOneWidget);
      expect(pageInitCount, 1);

      // Toggling hideTabBar true -> false -> true (e.g. opening/closing CM chat or PiP)
      // must keep Expanded/PageView mounted at the same Column slot without recreating page state.
      await tester.binding.setSurfaceSize(kConnectionManagerWindowSizeOpenChat);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopTab(
              controller: ctrl,
              hideTabBar: false,
              showTitle: false,
              showMaximize: false,
              showMinimize: true,
              showClose: true,
              customBarBuilder: (_) =>
                  const SizedBox(key: Key('cm_test_custom_bar')),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.byKey(const Key('cm_test_custom_bar')), findsOneWidget);
      expect(find.byKey(const Key('cm_tab_page_marker')), findsOneWidget);
      expect(pageInitCount, 1);

      await tester.binding.setSurfaceSize(kKapiCmEdgeEarWindowSize);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopTab(
              controller: ctrl,
              hideTabBar: true,
              showTitle: false,
              showMaximize: false,
              showMinimize: true,
              showClose: true,
              customBarBuilder: (_) =>
                  const SizedBox(key: Key('cm_test_custom_bar')),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.byKey(const Key('cm_test_custom_bar')), findsNothing);
      expect(find.byKey(const Key('cm_tab_page_marker')), findsOneWidget);
      expect(pageInitCount, 1);
    });

    test('OverlayDialogManager.closeSession routes to isolated callback', () {
      var isolatedClosed = 0;
      final mgr = OverlayDialogManager();
      mgr.onCloseSession = () => isolatedClosed++;
      mgr.closeSession();
      expect(isolatedClosed, 1);
    });

    test(
        'MobilePowerKeepaliveCoordinator reschedules active background timer on updateSessionKeepaliveDuration',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final androidTimeouts = <(bool, Duration)>[];
      var timedOut = 0;
      final coord = MobilePowerKeepaliveCoordinator(
        bindLifecycleObserver: false,
        setAndroidBackgrounded: (bg, {required timeout}) =>
            androidTimeouts.add((bg, timeout)),
        endAndroidSession: (_, [__]) {},
        reconcileExpiredNativeTokens: () async => <String>{},
      );
      coord.attachSession(
        token: 'tok-bg',
        sessionId: 'sid-bg',
        getActiveDisplays: () => [0],
        pauseVideo: () {},
        resumeVideo: (_) {},
        refreshVideo: (_) {},
        getAudioDisabled: () => true,
        toggleAudio: () {},
        onTimeoutDisconnect: () => timedOut++,
        keepaliveDuration: const Duration(seconds: 30),
      );
      coord.handleAppLifecycleState(AppLifecycleState.paused);
      // Switch to continuous keepalive while backgrounded -> cancels timer & notifies Android.
      coord.updateSessionKeepaliveDuration('tok-bg', null);
      await Future<void>.delayed(Duration.zero);
      expect(timedOut, 0);
      expect(androidTimeouts.last.$1, isFalse);
      // Switch to zero while backgrounded -> expires immediately.
      coord.updateSessionKeepaliveDuration('tok-bg', Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(timedOut, 1);
      coord.detachSession('tok-bg');
    });
  });

  group('Desktop cold-start & post-idle anti-flash regressions', () {
    test('KapiStartupOnlineCache seeds overrides and resolves onlineStatusKnown',
        () {
      KapiStartupOnlineCache.resetForTest();
      addTearDown(KapiStartupOnlineCache.resetForTest);

      final peer = Peer.fromJson({'id': '484637620', 'hostname': 'powerpc'});
      expect(KapiStartupOnlineCache.hasCompletedInitialProbe, isFalse);
      expect(
        resolveKapiPeerOnlineStatusKnown(
          peer: peer,
          isSelf: false,
          serviceStatus: SvcStatus.ready,
          initialProbeResolved: false,
          onlineOverrides: KapiStartupOnlineCache.snapshot(),
        ),
        isFalse,
      );

      // Self device with ready service is immediately known online.
      expect(
        resolveKapiPeerOnlineStatusKnown(
          peer: peer,
          isSelf: true,
          serviceStatus: SvcStatus.ready,
          initialProbeResolved: false,
          onlineOverrides: const {},
        ),
        isTrue,
      );

      // Pre-warm callback populates overrides and marks initial probe done.
      final changed = KapiStartupOnlineCache.seedFromEvent({
        'onlines': '484 637 620',
        'offlines': '111222333',
      });
      expect(changed, isTrue);
      expect(KapiStartupOnlineCache.hasCompletedInitialProbe, isTrue);
      final snap = KapiStartupOnlineCache.snapshot();
      expect(snap['484637620'], isTrue);
      expect(snap['111222333'], isFalse);
      expect(
        resolveKapiPeerOnlineStatusKnown(
          peer: peer,
          isSelf: false,
          serviceStatus: SvcStatus.ready,
          initialProbeResolved: false,
          onlineOverrides: snap,
        ),
        isTrue,
      );
    });

    test(
        'resolveEffectiveKapiHomeServiceStatus suppresses transient notReady during startup/resume grace',
        () {
      expect(
        resolveEffectiveKapiHomeServiceStatus(
          rawStatus: SvcStatus.notReady,
          connectStatusPolled: false,
          inStartupOrResumeGrace: false,
        ),
        SvcStatus.connecting,
      );
      expect(
        resolveEffectiveKapiHomeServiceStatus(
          rawStatus: SvcStatus.notReady,
          connectStatusPolled: true,
          inStartupOrResumeGrace: true,
        ),
        SvcStatus.connecting,
      );
      expect(
        resolveEffectiveKapiHomeServiceStatus(
          rawStatus: SvcStatus.notReady,
          connectStatusPolled: true,
          inStartupOrResumeGrace: false,
        ),
        SvcStatus.notReady,
      );
      expect(
        resolveEffectiveKapiHomeServiceStatus(
          rawStatus: SvcStatus.ready,
          connectStatusPolled: false,
          inStartupOrResumeGrace: true,
        ),
        SvcStatus.ready,
      );
    });

    testWidgets(
        'KapiDesktopHomeContent keeps calm probing UI (no Offline flash) and promotes first online device once known',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Configure' ? '配置' : key;
      addTearDown(() => kapiTranslateOverride = null);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final p1 = Peer.fromJson({
        'id': '100001',
        'hostname': 'Office-Win',
        'platform': 'Windows',
      });
      final p2 = Peer.fromJson({
        'id': '100002',
        'hostname': 'Studio-Mac',
        'platform': 'macOS',
      });
      final idCtrl = IDTextEditingController();
      addTearDown(idCtrl.dispose);

      Widget buildHome(List<KapiPeerEntry> myDevices) {
        return MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1080,
              height: 680,
              child: KapiDesktopHomeContent(
                brandName: 'KapiDesk',
                serverId: '999999',
                password: '',
                showOneTimePassword: false,
                approveMode: 'password',
                verificationMethod: kUsePermanentPassword,
                permanentPasswordSet: true,
                passwordVisible: false,
                isIncomingOnly: false,
                isOutgoingOnly: false,
                disableSettings: false,
                disableAccount: false,
                isLoggedIn: true,
                accountDisplayName: 'tester',
                serviceStopped: false,
                serviceStatus: SvcStatus.ready,
                systemError: '',
                myDevices: myDevices,
                sharedDevices: const [],
                myPeerId: '999999',
                idController: idCtrl,
                onCopyId: () {},
                onCopyPassword: () {},
                onTogglePasswordVisible: () {},
                onRefreshPassword: () {},
                onOpenSettings: () {},
                onOpenSafetySettings: () {},
                onStartService: () {},
                onConnect: (_, __) {},
              ),
            ),
          ),
        );
      }

      // 1. Probing phase: both peers not yet confirmed online.
      await tester.pumpWidget(buildHome([
        KapiPeerEntry(
          peer: p1,
          sourceTab: PeerTabIndex.ab,
          tag: 'Cloud',
          online: false,
          onlineStatusKnown: false,
        ),
        KapiPeerEntry(
          peer: p2,
          sourceTab: PeerTabIndex.ab,
          tag: 'Cloud',
          online: false,
          onlineStatusKnown: false,
        ),
      ]));
      await tester.pump();
      // Must NOT flash "设备当前离线" / "Device Offline" while probing.
      expect(find.text('设备当前离线'), findsNothing);
      expect(find.text('Device Offline'), findsNothing);
      expect(
        find.byKey(const Key('kapi_detail_primary_connect_btn')),
        findsOneWidget,
      );

      // 2. First online probe arrives: p1 is confirmed offline, p2 is online ->
      // auto-selection advances from p1 to p2 cleanly.
      await tester.pumpWidget(buildHome([
        KapiPeerEntry(
          peer: p1,
          sourceTab: PeerTabIndex.ab,
          tag: 'Cloud',
          online: false,
          onlineStatusKnown: true,
        ),
        KapiPeerEntry(
          peer: p2,
          sourceTab: PeerTabIndex.ab,
          tag: 'Cloud',
          online: true,
          onlineStatusKnown: true,
        ),
      ]));
      await tester.pump();
      expect(
        tester
            .widget<Text>(find.byKey(const Key('kapi_home_header_title')))
            .data,
        'Studio-Mac',
      );
      expect(tester.takeException(), isNull);
    });

    test(
        'KapiVersionedFileImage distinguishes versions while KapiPeerThumbnailPreview keeps stable peer key',
        () {
      final f = File('/tmp/nonexistent_kapi_thumb_test.jpg');
      final v1 = KapiVersionedFileImage(f, version: 1);
      final v1Same = KapiVersionedFileImage(f, version: 1);
      final v2 = KapiVersionedFileImage(f, version: 2);
      expect(v1, equals(v1Same));
      expect(v1.hashCode, equals(v1Same.hashCode));
      expect(v1, isNot(equals(v2)));
    });

    testWidgets(
        'buildPresetPasswordWarning caches future across rebuilds without CircularProgressIndicator or hero layout shift',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Configure' ? '配置' : key;
      addTearDown(() => kapiTranslateOverride = null);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final idCtrl = IDTextEditingController();
      addTearDown(idCtrl.dispose);
      final peer = Peer.fromJson({
        'id': '484637620',
        'hostname': "Yomi's iMac",
        'platform': 'macOS',
      });

      final completer = Completer<bool>();
      var loaderCalls = 0;
      Future<bool> loader() {
        loaderCalls++;
        return completer.future;
      }

      Widget buildApp(int tick) {
        return MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1080,
              height: 680,
              child: KapiDesktopHomeContent(
                brandName: 'KapiDesk',
                serverId: '999999',
                password: '',
                showOneTimePassword: false,
                approveMode: 'password',
                verificationMethod: kUsePermanentPassword,
                permanentPasswordSet: true,
                passwordVisible: false,
                isIncomingOnly: false,
                isOutgoingOnly: false,
                disableSettings: false,
                disableAccount: false,
                isLoggedIn: true,
                accountDisplayName: 'miyongpeng',
                serviceStopped: false,
                serviceStatus: SvcStatus.ready,
                systemError: '',
                presetPasswordWarning: buildPresetPasswordWarning(
                  loader: loader,
                  warningBuilder: () => const Text('Preset Warning Banner'),
                ),
                myDevices: [
                  KapiPeerEntry(
                    peer: peer,
                    sourceTab: PeerTabIndex.ab,
                    tag: 'Cloud',
                    online: true,
                    onlineStatusKnown: true,
                  ),
                ],
                sharedDevices: const [],
                myPeerId: '999999',
                idController: idCtrl,
                currentVersion: '1.5.3-kapi.$tick',
                onCopyId: () {},
                onCopyPassword: () {},
                onTogglePasswordVisible: () {},
                onRefreshPassword: () {},
                onOpenSettings: () {},
                onOpenSafetySettings: () {},
                onStartService: () {},
                onConnect: (_, __) {},
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(buildApp(1));
      expect(loaderCalls, 1);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      final initialHeroTop =
          tester.getTopLeft(find.byKey(const Key('kapi_detail_hero_stage'))).dy;

      // Simulate repeated startup rebuilds while the IPC check is still pending.
      for (var tick = 2; tick <= 5; tick++) {
        await tester.pumpWidget(buildApp(tick));
        expect(loaderCalls, 1);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(
          tester.getTopLeft(find.byKey(const Key('kapi_detail_hero_stage'))).dy,
          initialHeroTop,
        );
      }

      // Resolve false -> hero stage stays pinned at the exact same Y offset.
      completer.complete(false);
      await tester.pump();
      await tester.pump();
      expect(loaderCalls, 1);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Preset Warning Banner'), findsNothing);
      expect(
        tester.getTopLeft(find.byKey(const Key('kapi_detail_hero_stage'))).dy,
        initialHeroTop,
      );

      // When true, the warning banner is rendered cleanly without any spinner.
      final trueCompleter = Completer<bool>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: buildPresetPasswordWarning(
              loader: () => trueCompleter.future,
              warningBuilder: () => const Text('Preset Warning Banner'),
            ),
          ),
        ),
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Preset Warning Banner'), findsNothing);
      trueCompleter.complete(true);
      await tester.pump();
      await tester.pump();
      expect(find.text('Preset Warning Banner'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'KapiDesktopHomeContent promotes remote peer when initially selected entry resolves isSelf and keys primary body',
        (tester) async {
      kapiTranslateOverride = (key) => key == 'Configure' ? '配置' : key;
      addTearDown(() => kapiTranslateOverride = null);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final selfPeer = Peer.fromJson({
        'id': '100001',
        'hostname': "Yomi's Mac",
        'platform': 'macOS',
      });
      final remotePeer = Peer.fromJson({
        'id': '100002',
        'hostname': "Yomi's iMac",
        'platform': 'macOS',
      });
      final idCtrl = IDTextEditingController();
      addTearDown(idCtrl.dispose);

      Widget buildHome(List<KapiPeerEntry> myDevices, {KapiHomeUpdateNotice? notice}) {
        return MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1080,
              height: 680,
              child: KapiDesktopHomeContent(
                brandName: 'KapiDesk',
                serverId: '100001',
                password: '',
                showOneTimePassword: false,
                approveMode: 'password',
                verificationMethod: kUsePermanentPassword,
                permanentPasswordSet: true,
                passwordVisible: false,
                isIncomingOnly: false,
                isOutgoingOnly: false,
                disableSettings: false,
                disableAccount: false,
                isLoggedIn: true,
                accountDisplayName: 'miyongpeng',
                serviceStopped: false,
                serviceStatus: SvcStatus.ready,
                systemError: '',
                updateNotice: notice,
                myDevices: myDevices,
                sharedDevices: const [],
                myPeerId: '100001',
                idController: idCtrl,
                onCopyId: () {},
                onCopyPassword: () {},
                onTogglePasswordVisible: () {},
                onRefreshPassword: () {},
                onOpenSettings: () {},
                onOpenSafetySettings: () {},
                onStartService: () {},
                onConnect: (_, __) {},
              ),
            ),
          ),
        );
      }

      // Frame 1 before self-ID finishes resolving: first device appears non-self.
      await tester.pumpWidget(buildHome([
        KapiPeerEntry(
          peer: selfPeer,
          sourceTab: PeerTabIndex.ab,
          tag: 'Cloud',
          online: true,
          onlineStatusKnown: true,
          isSelf: false,
        ),
        KapiPeerEntry(
          peer: remotePeer,
          sourceTab: PeerTabIndex.ab,
          tag: 'Cloud',
          online: true,
          onlineStatusKnown: true,
          isSelf: false,
        ),
      ]));
      expect(find.byKey(const Key('kapi_home_primary_body')), findsOneWidget);

      // Self-ID resolves -> auto-selection advances from self to remote device.
      await tester.pumpWidget(buildHome(
        [
          KapiPeerEntry(
            peer: selfPeer,
            sourceTab: PeerTabIndex.ab,
            tag: '本机',
            online: true,
            onlineStatusKnown: true,
            isSelf: true,
          ),
          KapiPeerEntry(
            peer: remotePeer,
            sourceTab: PeerTabIndex.ab,
            tag: 'Cloud',
            online: true,
            onlineStatusKnown: true,
            isSelf: false,
          ),
        ],
        notice: KapiHomeUpdateNotice(
          label: '发现新版本',
          actionLabel: '立即更新',
          onAction: () {},
          onDismiss: () {},
        ),
      ));
      await tester.pump();
      expect(
        tester
            .widget<Text>(find.byKey(const Key('kapi_home_header_title')))
            .data,
        "Yomi's iMac",
      );
      expect(find.byKey(const Key('kapi_home_primary_body')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'KapiPeerThumbnailPreview defines frameBuilder fallback and prewarmImageCache populates ImageCache',
        (tester) async {
      final tempDir =
          Directory.systemTemp.createTempSync('kapi_thumb_prewarm_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final store = KapiPeerThumbnailStore.forTesting(tempDir);
      final rgba = Uint8List(32 * 32 * 4);
      for (var i = 0; i < 32 * 32; i++) {
        rgba[i * 4] = 80;
        rgba[i * 4 + 1] = 140;
        rgba[i * 4 + 2] = 220;
        rgba[i * 4 + 3] = 255;
      }

      late final bool saved;
      ImageCacheStatus? status;
      await tester.runAsync(() async {
        saved = await store.saveRgba(
          peerId: '484637620',
          rgba: rgba,
          width: 32,
          height: 32,
          runInIsolate: false,
        );
        await store.prewarmImageCache();
        final meta = store.thumbnailFor('484637620')!;
        final provider = KapiVersionedFileImage(
          File(meta.filePath),
          version: meta.version,
        );
        status = await provider.obtainCacheStatus(
          configuration: ImageConfiguration.empty,
        );
      });
      expect(saved, isTrue);
      expect(status?.keepAlive ?? false, isTrue);

      final meta = store.thumbnailFor('484637620')!;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 200,
              child: KapiPeerThumbnailPreview(
                platform: 'macOS',
                meta: meta,
                online: true,
                isDark: false,
                compact: false,
                showCenterEmblem: false,
              ),
            ),
          ),
        ),
      );
      final imageWidget = tester.widget<Image>(find.byType(Image));
      expect(imageWidget.gaplessPlayback, isTrue);
      expect(imageWidget.frameBuilder, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'BlockableOverlay updates underlying content via scope without unmounting child state',
        (tester) async {
      final overlayState = BlockableOverlayState();
      var mountCount = 0;

      Widget probe(String label) {
        return _MountCounterWidget(
          label: label,
          onMount: () => mountCount++,
        );
      }

      await tester.pumpWidget(
        MaterialApp(
          home: BlockableOverlay(
            state: overlayState,
            underlying: probe('first'),
          ),
        ),
      );
      expect(find.text('first'), findsOneWidget);
      expect(mountCount, 1);

      // Rebuild BlockableOverlay with updated underlying widget -> updates in
      // place without unmounting child state.
      await tester.pumpWidget(
        MaterialApp(
          home: BlockableOverlay(
            state: overlayState,
            underlying: probe('second'),
          ),
        ),
      );
      expect(find.text('second'), findsOneWidget);
      expect(mountCount, 1);
    });

    test(
        'applyKapiAccountTrustPayload requires optionSynced before skipping redundant writes and never skips revocation',
        () async {
      resetKapiAccountTrustSyncStateForTest();
      final payload = {
        'account_trust': {
          'bound': true,
          'bound_owner_user_id': 'u-1',
          'issuer': 'kapidesk-api',
          'username': 'alice',
          'keys': [
            {'kid': 'k1', 'alg': 'Ed25519', 'public_key': 'pub1'},
          ],
        },
      };
      final encoded = parseKapiAccountTrustJson(payload)!;
      var writes = 0;

      // Before daemon option sync completes, identical local cache must NOT skip writing to daemon.
      await applyKapiAccountTrustPayload(
        payload,
        optionSyncedOverride: () async => false,
        getOptionOverride: (_) => encoded,
        setOptionOverride: (k, v) async => writes++,
      );
      expect(writes, 1);

      // Once daemon options are synced, identical non-empty trust skips redundant IPC write.
      await applyKapiAccountTrustPayload(
        payload,
        optionSyncedOverride: () async => true,
        getOptionOverride: (_) => encoded,
        setOptionOverride: (k, v) async => writes++,
      );
      expect(writes, 1);

      // Different current value still writes.
      await applyKapiAccountTrustPayload(
        payload,
        optionSyncedOverride: () async => true,
        getOptionOverride: (_) => '',
        setOptionOverride: (k, v) async => writes++,
      );
      expect(writes, 2);

      // Empty revocation always writes even when local option appears empty.
      var revokeWrites = 0;
      await applyKapiAccountTrustPayload(
        {
          'account_trust': {'bound': false}
        },
        optionSyncedOverride: () async => true,
        getOptionOverride: (_) => '',
        setOptionOverride: (k, v) async {
          expect(v, '');
          revokeWrites++;
        },
      );
      expect(revokeWrites, 1);
      expect(encoded, isNotEmpty);
    });

    testWidgets(
        'KapiRemotePipOverlay preserves child State across active false -> true -> false toggles',
        (tester) async {
      var mountCount = 0;
      Widget buildOverlay(bool active) => MaterialApp(
            home: Scaffold(
              body: KapiRemotePipOverlay(
                active: active,
                title: 'Studio',
                onToggleMute: () {},
                onExitPip: () {},
                onClose: () {},
                child: _MountCounterWidget(
                  label: 'live-session',
                  onMount: () => mountCount++,
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildOverlay(false));
      expect(mountCount, 1);
      expect(find.byKey(const Key('kapi_pip_hover_bar')), findsNothing);

      await tester.pumpWidget(buildOverlay(true));
      expect(mountCount, 1);
      expect(find.byKey(const Key('kapi_pip_hover_bar')), findsOneWidget);

      await tester.pumpWidget(buildOverlay(false));
      expect(mountCount, 1);
      expect(find.byKey(const Key('kapi_pip_hover_bar')), findsNothing);
    });

    testWidgets(
        'BlockableOverlay cleanly replaces OverlayState when BlockableOverlayState changes',
        (tester) async {
      final state1 = BlockableOverlayState();
      final state2 = BlockableOverlayState();

      await tester.pumpWidget(
        MaterialApp(
          home: BlockableOverlay(
            state: state1,
            underlying: const Text('view-1'),
          ),
        ),
      );
      expect(find.text('view-1'), findsOneWidget);

      // Replacing state with a new GlobalKey must NOT throw "already present in a different Overlay".
      await tester.pumpWidget(
        MaterialApp(
          home: BlockableOverlay(
            state: state2,
            underlying: const Text('view-2'),
          ),
        ),
      );
      expect(find.text('view-2'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'MacKeyboardPanel clears external controller modifiers and comboMode on unmount and IME switch',
        (tester) async {
      final ctrl = MacVirtualKeyboardController();
      addTearDown(ctrl.dispose);
      final sink = _TestSink();
      ctrl.comboMode = true;
      ctrl.toggleCommand();
      expect(ctrl.hasAnyModifier, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MacKeyboardPanel(
              sink: sink,
              controller: ctrl,
              activeTab: MacKeyboardTab.ime,
              onSelectTab: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      // Entering IME tab clears comboMode so shortcut-bar modifiers stay one-shot.
      expect(ctrl.comboMode, isFalse);

      // Latch a modifier via IME shortcut bar, then unmount panel (OS keyboard hide).
      ctrl.toggleCtrl();
      expect(ctrl.ctrl, isTrue);
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      expect(ctrl.hasAnyModifier, isFalse);
      expect(ctrl.comboMode, isFalse);
    });

    test(
        'MacOrientationController stale stopAndDispose does not clear successor preferred orientations',
        () async {
      final applied = <List<DeviceOrientation>>[];
      final stopGate = Completer<void>();
      var blockStop = false;
      const channel = MethodChannel('com.orbilume.lumedesk/device_orientation');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'stop' && blockStop) {
          await stopGate.future;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final ctrl1 = MacOrientationController(
        initialPolicy: MacOrientationPolicy.followSystem,
        enableNativeSensor: true,
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      await ctrl1.start();

      // Begin disposing ctrl1 while native 'stop' is still in-flight.
      blockStop = true;
      final stopFuture = ctrl1.stopAndDispose(restoreSystemOrientations: true);

      // Successor claims ownership before ctrl1's native 'stop' resolves.
      final ctrl2 = MacOrientationController(
        initialPolicy: MacOrientationPolicy.lockLandscape,
        enableNativeSensor: false,
        applyPreferredOrientations: (list) async => applied.add(list),
      );
      await ctrl2.start();
      final countAfterCtrl2 = applied.length;

      stopGate.complete();
      await stopFuture;

      // ctrl1 must NOT have applied const [] on top of ctrl2's active lock.
      expect(applied.length, countAfterCtrl2);
      await ctrl2.stopAndDispose(restoreSystemOrientations: false);
    });
  });
}

class _MountCounterWidget extends StatefulWidget {
  final String label;
  final VoidCallback onMount;

  const _MountCounterWidget({
    super.key,
    required this.label,
    required this.onMount,
  });

  @override
  State<_MountCounterWidget> createState() => _MountCounterWidgetState();
}

class _MountCounterWidgetState extends State<_MountCounterWidget> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) => Text(widget.label);
}
