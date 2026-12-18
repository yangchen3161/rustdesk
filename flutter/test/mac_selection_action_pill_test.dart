import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_selection_action_pill.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeActionSink implements MacGestureActionSink {
  final List<String> log = [];
  final List<Offset> directMoves = [];
  bool canvasLocked = false;
  Rect remoteRect = const Rect.fromLTWH(0, 0, 400, 800);

  @override
  bool get isCanvasLocked => canvasLocked;

  @override
  void setCanvasLocked(bool locked) => canvasLocked = locked;

  @override
  bool isBlocked(Offset localPosition) => false;

  @override
  bool isInRemoteRect(Offset localPosition) =>
      remoteRect.contains(localPosition);

  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async {
    directMoves.add(localPosition);
    log.add('move(${localPosition.dx.round()},${localPosition.dy.round()})');
    return true;
  }

  @override
  Future<void> moveCursorByDelta(Offset delta,
      {required bool isTouchMode}) async {
    log.add('delta(${delta.dx.round()},${delta.dy.round()})');
  }

  @override
  Future<void> tapMouse(MouseButtons button) async {
    log.add('tap(${button.name})');
  }

  @override
  Future<void> mouseDown(MouseButtons button) async {
    log.add('down(${button.name})');
  }

  @override
  Future<void> mouseUp(MouseButtons button) async {
    log.add('up(${button.name})');
  }

  @override
  void sendTrackpadScroll(int dx, int dy) {
    log.add('scroll($dx,$dy)');
  }

  @override
  void panCanvas(Offset delta) {
    log.add('pan(${delta.dx.round()},${delta.dy.round()})');
  }

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) {
    log.add('scale(${scaleFactor.toStringAsFixed(2)})');
  }

  @override
  void resetCanvas() => log.add('resetCanvas');

  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) async {
    final mods = <String>[
      if (command) 'cmd',
      if (ctrl) 'ctrl',
      if (alt) 'alt',
      if (shift) 'shift',
    ].join('+');
    log.add('combo($mods:$vkName)');
  }

  @override
  void triggerHaptic(MacHapticType type) {}

  @override
  void showStatusHint(String? message, {bool transient = true}) {}
}

void main() {
  group('MacGestureConfig autoCopyOnMagnifierSelectMacOs', () {
    test('defaults to false and round-trips through JSON and copyWith', () {
      const defaults = MacGestureConfig();
      expect(defaults.autoCopyOnMagnifierSelectMacOs, isFalse);

      final enabled = defaults.copyWith(autoCopyOnMagnifierSelectMacOs: true);
      expect(enabled.autoCopyOnMagnifierSelectMacOs, isTrue);
      expect(enabled == defaults, isFalse);

      final restored = MacGestureConfig.fromJson(enabled.toJson());
      expect(restored.autoCopyOnMagnifierSelectMacOs, isTrue);
      expect(restored, equals(enabled));
    });
  });

  group('computeSelectionPillPlacement & distanceToSelectionBounds', () {
    test('places pill above selection when space is available', () {
      final p = computeSelectionPillPlacement(
        anchor: const Offset(200, 300),
        selectionTopY: 292,
        selectionBottomY: 308,
        viewportSize: const Size(390, 844),
        safePadding: const EdgeInsets.only(top: 47, bottom: 34),
        pillSize: const Size(248, 47),
      );
      expect(p.placedAbove, isTrue);
      expect(p.topLeft.dy, closeTo(292 - 14 - 47, 0.01));
      expect(p.topLeft.dx, closeTo(200 - 124, 0.01));
      expect(p.pointerOffsetX, closeTo(124, 0.01));
    });

    test('flips pill below selection near top notch and clamps horizontally',
        () {
      final p = computeSelectionPillPlacement(
        anchor: const Offset(25, 65),
        selectionTopY: 60,
        selectionBottomY: 74,
        viewportSize: const Size(390, 844),
        safePadding: const EdgeInsets.only(top: 47, bottom: 34),
        pillSize: const Size(248, 47),
      );
      expect(p.placedAbove, isFalse);
      expect(p.topLeft.dy, closeTo(74 + 14, 0.01));
      expect(p.topLeft.dx, closeTo(10, 0.01));
      expect(p.pointerOffsetX, greaterThanOrEqualTo(18));
    });

    test('distanceToSelectionBounds measures distance to full selection box',
        () {
      const start = Offset(60, 200);
      const end = Offset(300, 200);
      expect(distanceToSelectionBounds(const Offset(180, 200), start, end), 0);
      expect(
          distanceToSelectionBounds(const Offset(290, 230), start, end), 30.0);
      expect(
          distanceToSelectionBounds(const Offset(20, 200), start, end), 40.0);
    });
  });

  group('Magnifier drag-select floating pill, auto-copy & 3s right-tap snap',
      () {
    Future<void> performMagnifierDragSelect(
      WidgetTester tester,
      MacTouchGestureController ctrl, {
      required Offset start,
      required Offset end,
      Duration t0 = Duration.zero,
    }) async {
      ctrl.handlePointerDown(PointerDownEvent(
        pointer: 1,
        position: start,
        timeStamp: t0,
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump(const Duration(milliseconds: 220));
      expect(ctrl.promoteMagnifierToSelection(), isTrue);
      ctrl.handlePointerMove(PointerMoveEvent(
        pointer: 1,
        position: end,
        delta: end - start,
        timeStamp: t0 + const Duration(milliseconds: 260),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerUp(PointerUpEvent(
        pointer: 1,
        position: end,
        timeStamp: t0 + const Duration(milliseconds: 300),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
    }

    testWidgets(
        'shows floating selection pill on magnifier drag release and dispatches copy/paste/cut/right-click',
        (tester) async {
      final sink = _FakeActionSink();
      final bus = MacTouchFeedbackBus();
      var config = const MacGestureConfig(enableDirectTouchMagnifier: true);
      final ctrl = MacTouchGestureController(
        sink: sink,
        configProvider: () => config,
        peerPlatformProvider: () => kPeerPlatformMacOS,
        feedback: bus,
        clickPulseDuration: Duration.zero,
      );
      addTearDown(() {
        ctrl.dispose();
        bus.dispose();
      });

      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(80, 260),
        end: const Offset(240, 260),
      );

      final menu = bus.selectionMenu;
      expect(menu, isNotNull);
      expect(menu!.autoCopied, isFalse);
      expect(menu.selectionMidpoint, const Offset(160, 260));
      expect(sink.log.where((e) => e.startsWith('combo(')), isEmpty);

      // Copy button sends Cmd+C and dismisses pill.
      await ctrl.triggerSelectionCopy();
      expect(bus.selectionMenu, isNull);
      expect(sink.log, contains('combo(cmd:VK_C)'));

      // Re-select and test Cut + Right-click at selection midpoint.
      sink.log.clear();
      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(100, 320),
        end: const Offset(220, 320),
        t0: const Duration(seconds: 1),
      );
      await ctrl.triggerSelectionCut();
      expect(sink.log, contains('combo(cmd:VK_X)'));
      expect(bus.selectionMenu, isNull);

      sink.log.clear();
      sink.directMoves.clear();
      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(100, 320),
        end: const Offset(220, 320),
        t0: const Duration(seconds: 2),
      );
      final mid = bus.selectionMenu!.selectionMidpoint;
      await ctrl.triggerSelectionRightClick(mid);
      expect(bus.selectionMenu, isNull);
      expect(sink.directMoves.last, const Offset(160, 320));
      expect(sink.log, contains('down(right)'));
      expect(sink.log, contains('up(right)'));
    });

    testWidgets(
        'auto-copies on macOS when toggle enabled, never blind-sends Ctrl+C on Windows',
        (tester) async {
      final sink = _FakeActionSink();
      final bus = MacTouchFeedbackBus();
      var platform = kPeerPlatformMacOS;
      const config = MacGestureConfig(
        enableDirectTouchMagnifier: true,
        autoCopyOnMagnifierSelectMacOs: true,
      );
      final ctrl = MacTouchGestureController(
        sink: sink,
        configProvider: () => config,
        peerPlatformProvider: () => platform,
        feedback: bus,
        clickPulseDuration: Duration.zero,
        autoCopyDelay: const Duration(milliseconds: 50),
      );
      addTearDown(() {
        ctrl.dispose();
        bus.dispose();
      });

      // macOS: auto-copies Cmd+C after settle delay.
      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(80, 260),
        end: const Offset(220, 260),
      );
      expect(bus.selectionMenu, isNotNull);
      expect(bus.selectionMenu!.autoCopied, isTrue);
      expect(sink.log.where((e) => e == 'combo(cmd:VK_C)'), isEmpty);

      await tester.pump(const Duration(milliseconds: 60));
      expect(sink.log, contains('combo(cmd:VK_C)'));

      // Tapping Paste before delay fires cancels pending auto-copy so clipboard isn't clobbered.
      sink.log.clear();
      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(80, 260),
        end: const Offset(220, 260),
        t0: const Duration(seconds: 1),
      );
      await ctrl.triggerSelectionPaste();
      await tester.pump(const Duration(milliseconds: 80));
      expect(sink.log, contains('combo(cmd:VK_V)'));
      expect(sink.log.where((e) => e == 'combo(cmd:VK_C)'), isEmpty);

      // Windows: NEVER blind-sends Ctrl+C even when macOS auto-copy switch is ON.
      sink.log.clear();
      platform = kPeerPlatformWindows;
      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(80, 260),
        end: const Offset(220, 260),
        t0: const Duration(seconds: 2),
      );
      expect(bus.selectionMenu, isNotNull);
      expect(bus.selectionMenu!.autoCopied, isFalse);
      await tester.pump(const Duration(milliseconds: 100));
      expect(sink.log.where((e) => e.contains('VK_C')), isEmpty);
    });

    testWidgets(
        'short magnifier release (< 12px) and normal double-tap drag do not show pill',
        (tester) async {
      final sink = _FakeActionSink();
      final bus = MacTouchFeedbackBus();
      final ctrl = MacTouchGestureController(
        sink: sink,
        configProvider: () =>
            const MacGestureConfig(enableDirectTouchMagnifier: true),
        peerPlatformProvider: () => kPeerPlatformMacOS,
        feedback: bus,
        clickPulseDuration: Duration.zero,
      );
      addTearDown(() {
        ctrl.dispose();
        bus.dispose();
      });

      // Tiny 4px jitter during magnifier select -> no pill.
      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(100, 200),
        end: const Offset(104, 200),
      );
      expect(bus.selectionMenu, isNull);

      // Tap-and-drag (typical window drag) -> no pill.
      ctrl.handlePointerDown(const PointerDownEvent(
        pointer: 10,
        position: Offset(100, 100),
        timeStamp: Duration(seconds: 1),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerUp(const PointerUpEvent(
        pointer: 10,
        position: Offset(100, 100),
        timeStamp: Duration(seconds: 1, milliseconds: 40),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerDown(const PointerDownEvent(
        pointer: 11,
        position: Offset(102, 102),
        timeStamp: Duration(seconds: 1, milliseconds: 120),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerMove(const PointerMoveEvent(
        pointer: 11,
        position: Offset(220, 102),
        delta: Offset(118, 0),
        timeStamp: Duration(seconds: 1, milliseconds: 180),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerUp(const PointerUpEvent(
        pointer: 11,
        position: Offset(220, 102),
        timeStamp: Duration(seconds: 1, milliseconds: 220),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
      expect(bus.selectionMenu, isNull);
    });

    testWidgets(
        'two-finger tap within 3s near selection snaps right-click to selection midpoint',
        (tester) async {
      final sink = _FakeActionSink();
      final bus = MacTouchFeedbackBus();
      final ctrl = MacTouchGestureController(
        sink: sink,
        configProvider: () =>
            const MacGestureConfig(enableDirectTouchMagnifier: true),
        peerPlatformProvider: () => kPeerPlatformMacOS,
        feedback: bus,
        clickPulseDuration: Duration.zero,
      );
      addTearDown(() {
        ctrl.dispose();
        bus.dispose();
      });

      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(80, 260),
        end: const Offset(240, 260),
        t0: Duration.zero,
      );
      expect(bus.selectionMenu, isNotNull);

      sink.directMoves.clear();
      // Slightly off-line two-finger tap (focal at 210, 305 -> 45px below line, within 84px).
      const tapTs = Duration(milliseconds: 900);
      ctrl.handlePointerDown(const PointerDownEvent(
        pointer: 20,
        position: Offset(180, 305),
        timeStamp: tapTs,
        kind: PointerDeviceKind.touch,
      ));
      expect(bus.selectionMenu, isNull); // Pill dismissed cleanly.
      ctrl.handlePointerDown(PointerDownEvent(
        pointer: 21,
        position: const Offset(240, 305),
        timeStamp: tapTs + const Duration(milliseconds: 20),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerUp(PointerUpEvent(
        pointer: 20,
        position: const Offset(180, 305),
        timeStamp: tapTs + const Duration(milliseconds: 80),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerUp(PointerUpEvent(
        pointer: 21,
        position: const Offset(240, 305),
        timeStamp: tapTs + const Duration(milliseconds: 90),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();

      // Snapped to exact selection midpoint (160, 260) instead of raw focal (210, 305)!
      expect(sink.directMoves.last, const Offset(160, 260));
    });

    testWidgets(
        'two-finger tap far away or after 3s window does not snap to stale selection',
        (tester) async {
      final sink = _FakeActionSink();
      final bus = MacTouchFeedbackBus();
      final ctrl = MacTouchGestureController(
        sink: sink,
        configProvider: () =>
            const MacGestureConfig(enableDirectTouchMagnifier: true),
        peerPlatformProvider: () => kPeerPlatformMacOS,
        feedback: bus,
        clickPulseDuration: Duration.zero,
      );
      addTearDown(() {
        ctrl.dispose();
        bus.dispose();
      });

      await performMagnifierDragSelect(
        tester,
        ctrl,
        start: const Offset(80, 260),
        end: const Offset(240, 260),
        t0: Duration.zero,
      );

      sink.directMoves.clear();
      // Far away tap at y=600 (> 84px from selection).
      const tapTs = Duration(milliseconds: 800);
      ctrl.handlePointerDown(const PointerDownEvent(
        pointer: 30,
        position: Offset(170, 600),
        timeStamp: tapTs,
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerDown(PointerDownEvent(
        pointer: 31,
        position: const Offset(230, 600),
        timeStamp: tapTs + const Duration(milliseconds: 10),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerUp(PointerUpEvent(
        pointer: 30,
        position: const Offset(170, 600),
        timeStamp: tapTs + const Duration(milliseconds: 60),
        kind: PointerDeviceKind.touch,
      ));
      ctrl.handlePointerUp(PointerUpEvent(
        pointer: 31,
        position: const Offset(230, 600),
        timeStamp: tapTs + const Duration(milliseconds: 70),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();

      expect(sink.directMoves.last, const Offset(200, 600));
    });

    testWidgets(
        'MacSelectionActionPill renders buttons, auto-dismisses, and passes outside taps through',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var copied = 0;
      var pasted = 0;
      var cut = 0;
      var rightClicked = 0;
      var autoDismissed = 0;
      var canvasTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 844,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (_) => canvasTaps++,
                    child: const SizedBox.expand(),
                  ),
                  MacSelectionActionPill(
                    menu: const MacSelectionActionMenuState(
                      anchorLocalPos: Offset(200, 300),
                      selectionMidpoint: Offset(200, 300),
                      selectionTopY: 292,
                      selectionBottomY: 308,
                      isDirectTouch: true,
                      isMacPeer: true,
                      autoCopied: false,
                      autoDismiss: Duration(seconds: 4),
                    ),
                    resolvedAnchor: const Offset(200, 300),
                    onCopy: () => copied++,
                    onPaste: () => pasted++,
                    onCut: () => cut++,
                    onRightClick: () => rightClicked++,
                    onAutoDismiss: () => autoDismissed++,
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(const ValueKey('mac-selection-action-pill')),
          findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mac-selection-action-copy')));
      await tester.tap(find.byKey(const ValueKey('mac-selection-action-paste')));
      await tester.tap(find.byKey(const ValueKey('mac-selection-action-cut')));
      await tester
          .tap(find.byKey(const ValueKey('mac-selection-action-right-click')));
      expect(copied, 1);
      expect(pasted, 1);
      expect(cut, 1);
      expect(rightClicked, 1);
      // Tapping buttons on the pill MUST NOT leak to the canvas Listener underneath!
      expect(canvasTaps, 0);

      // Tapping outside the pill MUST reach the canvas Listener underneath!
      await tester.tapAt(const Offset(50, 700));
      expect(canvasTaps, 1);

      // Auto-dismiss fires after 4s timeout.
      expect(autoDismissed, 0);
      await tester.pump(const Duration(seconds: 4));
      expect(autoDismissed, 1);
    });
  });
}
