import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_capsule.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingSink implements MacGestureActionSink {
  @override
  bool isCanvasLocked = false;

  final List<Offset> cursorMovesTo = [];
  final List<Offset> cursorDeltas = [];
  final List<(String, MouseButtons)> mouseEvents = [];
  final List<(int, int)> trackpadScrolls = [];
  final List<Offset> canvasPans = [];
  final List<double> canvasScales = [];
  final List<String> combos = [];
  final List<MacHapticType> haptics = [];
  final List<String?> hints = [];
  int resetCount = 0;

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
      {required bool isTouchMode}) async {
    cursorDeltas.add(delta);
  }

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
  void sendTrackpadScroll(int dx, int dy) {
    trackpadScrolls.add((dx, dy));
  }

  @override
  void panCanvas(Offset delta) {
    canvasPans.add(delta);
  }

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) {
    canvasScales.add(scaleFactor);
  }

  @override
  void resetCanvas() {
    resetCount++;
  }

  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) async {
    final mods = <String>[
      if (ctrl) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
      if (command) 'Cmd',
    ];
    combos.add(mods.isEmpty ? vkName : '${mods.join('+')}+$vkName');
  }

  @override
  void triggerHaptic(MacHapticType type) => haptics.add(type);

  @override
  void showStatusHint(String? message, {bool transient = true}) =>
      hints.add(message);
}

PointerDownEvent _down(int pointer, Offset pos, int ms) => PointerDownEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

PointerMoveEvent _move(int pointer, Offset pos, int ms) => PointerMoveEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

PointerUpEvent _up(int pointer, Offset pos, int ms) => PointerUpEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

PointerCancelEvent _cancel(int pointer, Offset pos, int ms) => PointerCancelEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

void main() {
  group('MacGestureConfig & MacBackNavigationGuard', () {
    test('activates by default only for macOS peers and disables 3-finger down',
        () {
      const cfg = MacGestureConfig();
      expect(cfg.isEffectiveForPeer(kPeerPlatformMacOS), isTrue);
      expect(cfg.isEffectiveForPeer(kPeerPlatformWindows), isFalse);
      expect(cfg.isEffectiveForPeer(kPeerPlatformLinux), isFalse);
      expect(cfg.enableThreeFingerSwipeDown, isFalse);

      final roundTripped = MacGestureConfig.fromJson(cfg
          .copyWith(
            enabledOverride: false,
            preset: MacGesturePreset.enhancedTrackpad,
            naturalScroll: false,
            enableThreeFingerSwipeDown: true,
          )
          .toJson());
      expect(roundTripped.isEffectiveForPeer(kPeerPlatformMacOS), isFalse);
      expect(roundTripped.preset, MacGesturePreset.enhancedTrackpad);
      expect(roundTripped.naturalScroll, isFalse);
      expect(roundTripped.enableThreeFingerSwipeDown, isTrue);
    });

    test('maps first Android back swipe to Mac back and rapid second to exit',
        () {
      final guard = MacBackNavigationGuard(
        exitConfirmWindow: const Duration(milliseconds: 1800),
      );
      final t0 = DateTime(2026, 1, 1, 12, 0, 0);
      expect(guard.onSystemBack(now: t0), MacBackDecision.navigateMacBack);
      expect(
        guard.onSystemBack(now: t0.add(const Duration(milliseconds: 700))),
        MacBackDecision.allowSessionClose,
      );
      // After consuming exit, next press starts fresh.
      expect(
        guard.onSystemBack(now: t0.add(const Duration(milliseconds: 1000))),
        MacBackDecision.navigateMacBack,
      );
      // After window expires, stays on Mac back.
      expect(
        guard.onSystemBack(now: t0.add(const Duration(milliseconds: 3500))),
        MacBackDecision.navigateMacBack,
      );
    });
  });

  group('Direct touch scroll preset', () {
    testWidgets(
        'single-finger tap pre-hovers on down, absorbs 12px thumb jitter, and emits pulsed click',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(120, 200), 0));
        // Pre-hover fires immediately on finger down.
        expect(sink.cursorMovesTo, [const Offset(120, 200)]);

        // 12px finger-pad jitter must stay within kTouchSlop (16px) and still click.
        controller.handlePointerMove(_move(1, const Offset(132, 200), 25));
        controller.handlePointerUp(_up(1, const Offset(132, 200), 60));
        await tester.pump(const Duration(milliseconds: 50));

        expect(sink.trackpadScrolls, isEmpty);
        expect(sink.cursorMovesTo.last, const Offset(132, 200));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'single-finger swipe scrolls smoothly with inertia and stops on touch',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(200, 400), 0));
        controller.handlePointerMove(_move(1, const Offset(200, 380), 16));
        controller.handlePointerMove(_move(1, const Offset(200, 340), 32));
        controller.handlePointerMove(_move(1, const Offset(200, 290), 48));
        controller.handlePointerUp(_up(1, const Offset(200, 290), 52));

        expect(sink.cursorMovesTo, [const Offset(200, 400)]);
        expect(sink.trackpadScrolls, isNotEmpty);
        expect(sink.trackpadScrolls.every((e) => e.$2 < 0), isTrue);
        expect(controller.isFlingActive, isTrue);

        final countBeforeFling = sink.trackpadScrolls.length;
        await tester.pump(const Duration(milliseconds: 80));
        expect(sink.trackpadScrolls.length, greaterThan(countBeforeFling));

        // Touching again halts fling immediately.
        controller.handlePointerDown(_down(2, const Offset(200, 300), 150));
        expect(controller.isFlingActive, isFalse);
        controller.handlePointerCancel(_cancel(2, const Offset(200, 300), 160));
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'tap-and-drag holds left button and releases cleanly on cancel',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // First quick tap
        controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
        controller.handlePointerUp(_up(1, const Offset(100, 100), 40));
        await tester.pump(const Duration(milliseconds: 40));
        sink.mouseEvents.clear();

        // Second tap held & dragged within window
        controller.handlePointerDown(_down(2, const Offset(102, 101), 120));
        controller.handlePointerMove(_move(2, const Offset(130, 101), 150));
        await tester.pump();
        expect(controller.isLeftButtonHeld, isTrue);
        expect(sink.mouseEvents, [('down', MouseButtons.left)]);

        controller.handlePointerCancel(_cancel(2, const Offset(130, 101), 170));
        expect(controller.isLeftButtonHeld, isFalse);
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'long press triggers right click on lift, precision cursor on move',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // Long press -> lift => right click
        controller.handlePointerDown(_down(1, const Offset(150, 150), 0));
        await tester.pump(const Duration(milliseconds: 450));
        controller.handlePointerUp(_up(1, const Offset(150, 150), 460));
        await tester.pump();
        expect(sink.mouseEvents, [('tap', MouseButtons.right)]);

        sink.mouseEvents.clear();
        sink.cursorDeltas.clear();

        // Long press -> move => precision damped cursor movement, no right click
        controller.handlePointerDown(_down(2, const Offset(150, 150), 600));
        await tester.pump(const Duration(milliseconds: 450));
        controller.handlePointerMove(_move(2, const Offset(170, 150), 1060));
        controller.handlePointerMove(_move(2, const Offset(190, 150), 1080));
        controller.handlePointerUp(_up(2, const Offset(190, 150), 1100));
        await tester.pump();

        expect(sink.mouseEvents, isEmpty);
        expect(sink.cursorDeltas, isNotEmpty);
        expect(sink.cursorDeltas.first.dx, closeTo(20 * 0.35, 0.01));
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'two-finger pinch zooms canvas unlocked and sends Cmd +/- when locked',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // Unlocked: scales local canvas
        controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
        controller.handlePointerDown(_down(2, const Offset(200, 200), 10));
        controller.handlePointerMove(_move(1, const Offset(70, 200), 30));
        controller.handlePointerMove(_move(2, const Offset(230, 200), 30));
        controller.handlePointerUp(_up(1, const Offset(70, 200), 60));
        controller.handlePointerUp(_up(2, const Offset(230, 200), 75));

        expect(sink.canvasScales, isNotEmpty);
        expect(sink.combos, isEmpty);
        // Async finger lift must not emit a stray left tap.
        await tester.pump();
        expect(sink.mouseEvents, isEmpty);

        // Locked: translates pinch into remote Cmd + '+'
        sink.isCanvasLocked = true;
        sink.canvasScales.clear();
        controller.handlePointerDown(_down(3, const Offset(100, 200), 200));
        controller.handlePointerDown(_down(4, const Offset(200, 200), 210));
        controller.handlePointerMove(_move(3, const Offset(80, 200), 230));
        controller.handlePointerMove(_move(4, const Offset(220, 200), 230));
        controller.handlePointerUp(_up(3, const Offset(80, 200), 250));
        controller.handlePointerUp(_up(4, const Offset(220, 200), 260));

        expect(sink.canvasScales, isEmpty);
        expect(sink.combos, contains('Cmd+VK_PLUS'));
      } finally {
        controller.dispose();
      }
    });

    testWidgets('two-finger quick tap triggers right click', (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
        controller.handlePointerDown(_down(2, const Offset(160, 200), 15));
        controller.handlePointerUp(_up(1, const Offset(100, 200), 80));
        controller.handlePointerUp(_up(2, const Offset(160, 200), 90));
        await tester.pump();

        expect(sink.mouseEvents, [('tap', MouseButtons.right)]);
      } finally {
        controller.dispose();
      }
    });

    testWidgets('three-finger gestures map Mac shortcuts and guard swipe-down',
        (tester) async {
      final sink = _RecordingSink();
      var config = const MacGestureConfig(
        preset: MacGesturePreset.directTouchScroll,
      );
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => config,
      );
      try {
        // Three-finger swipe right -> previous desktop (Ctrl+VK_LEFT)
        controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
        controller.handlePointerDown(_down(2, const Offset(130, 200), 5));
        controller.handlePointerDown(_down(3, const Offset(160, 200), 10));
        controller.handlePointerMove(_move(1, const Offset(170, 200), 40));
        controller.handlePointerMove(_move(2, const Offset(200, 200), 40));
        controller.handlePointerMove(_move(3, const Offset(230, 200), 40));
        controller.handlePointerUp(_up(1, const Offset(170, 200), 60));
        controller.handlePointerUp(_up(2, const Offset(200, 200), 65));
        controller.handlePointerUp(_up(3, const Offset(230, 200), 70));
        expect(sink.combos, ['Ctrl+VK_LEFT']);

        // Three-finger swipe down is disabled by default (OEM screenshot guard)
        sink.combos.clear();
        controller.handlePointerDown(_down(4, const Offset(100, 200), 100));
        controller.handlePointerDown(_down(5, const Offset(130, 200), 105));
        controller.handlePointerDown(_down(6, const Offset(160, 200), 110));
        controller.handlePointerMove(_move(4, const Offset(100, 270), 140));
        controller.handlePointerMove(_move(5, const Offset(130, 270), 140));
        controller.handlePointerMove(_move(6, const Offset(160, 270), 140));
        controller.handlePointerUp(_up(4, const Offset(100, 270), 160));
        controller.handlePointerUp(_up(5, const Offset(130, 270), 165));
        controller.handlePointerUp(_up(6, const Offset(160, 270), 170));
        expect(sink.combos, isEmpty);

        // Explicitly enabling three-finger swipe down triggers App Exposé
        config = config.copyWith(enableThreeFingerSwipeDown: true);
        controller.handlePointerDown(_down(7, const Offset(100, 200), 200));
        controller.handlePointerDown(_down(8, const Offset(130, 200), 205));
        controller.handlePointerDown(_down(9, const Offset(160, 200), 210));
        controller.handlePointerMove(_move(7, const Offset(100, 270), 240));
        controller.handlePointerMove(_move(8, const Offset(130, 270), 240));
        controller.handlePointerMove(_move(9, const Offset(160, 270), 240));
        controller.handlePointerUp(_up(7, const Offset(100, 270), 260));
        controller.handlePointerUp(_up(8, const Offset(130, 270), 265));
        controller.handlePointerUp(_up(9, const Offset(160, 270), 270));
        expect(sink.combos, ['Ctrl+VK_DOWN']);
      } finally {
        controller.dispose();
      }
    });
  });

  group('Enhanced trackpad preset & capsule swipe classifier', () {
    test('nonlinear acceleration scales fast cursor swipes higher than slow',
        () {
      final slow = MacTouchGestureController.computeCursorGain(40, 1.0);
      final fast = MacTouchGestureController.computeCursorGain(1500, 1.0);
      expect(slow, lessThan(1.0));
      expect(fast, greaterThan(2.0));
    });

    testWidgets(
        'two-finger parallel drag scrolls smoothly in enhanced trackpad mode',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.enhancedTrackpad,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(120, 300), 0));
        controller.handlePointerDown(_down(2, const Offset(180, 300), 10));
        controller.handlePointerMove(_move(1, const Offset(120, 270), 30));
        controller.handlePointerMove(_move(2, const Offset(180, 270), 30));
        controller.handlePointerMove(_move(1, const Offset(120, 230), 50));
        controller.handlePointerMove(_move(2, const Offset(180, 230), 50));
        controller.handlePointerUp(_up(1, const Offset(120, 230), 70));
        controller.handlePointerUp(_up(2, const Offset(180, 230), 75));

        expect(sink.trackpadScrolls, isNotEmpty);
        expect(sink.canvasScales, isEmpty);
      } finally {
        controller.dispose();
      }
    });

    test('classifyCapsuleSwipe identifies all 4 directions and deadzone', () {
      expect(classifyCapsuleSwipe(const Offset(10, 10)),
          CapsuleSwipeDirection.none);
      expect(classifyCapsuleSwipe(const Offset(-45, 8)),
          CapsuleSwipeDirection.left);
      expect(classifyCapsuleSwipe(const Offset(45, -10)),
          CapsuleSwipeDirection.right);
      expect(classifyCapsuleSwipe(const Offset(5, -40)),
          CapsuleSwipeDirection.up);
      expect(classifyCapsuleSwipe(const Offset(-6, 40)),
          CapsuleSwipeDirection.down);
    });

    testWidgets(
        'expanding stack keeps zero-intrinsic-size CustomPaint canvas full-screen',
        (tester) async {
      const canvasKey = ValueKey('remote-canvas-container');
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 390,
              height: 500,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(
                    key: canvasKey,
                    child: Stack(
                      children: [
                        CustomPaint(painter: _NoopPainter()),
                      ],
                    ),
                  ),
                  const Positioned.fill(
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: SizedBox(width: 100, height: 32),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(tester.getSize(find.byKey(canvasKey)), const Size(390, 500));
    });

    testWidgets(
        'cursorless touch emits ripples, upward-offset precision reticle, and optional auto-click',
        (tester) async {
      final sink = _RecordingSink();
      final bus = MacTouchFeedbackBus.instance..resetAll();
      var config = const MacGestureConfig(
        preset: MacGesturePreset.directTouchScroll,
        cursorVisibility: MacCursorVisibilityMode.smartAuto,
        precisionAutoClickOnRelease: true,
      );
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => config,
        feedback: bus,
      );
      try {
        expect(config.shouldHideLegacyArrow, isTrue);

        // Single-finger tap emits leftTap ripple and keeps reticle hidden.
        controller.handlePointerDown(_down(1, const Offset(180, 300), 0));
        expect(bus.holdOrigin, const Offset(180, 300));
        controller.handlePointerUp(_up(1, const Offset(180, 300), 50));
        await tester.pump(const Duration(milliseconds: 40));
        expect(bus.ripples, hasLength(1));
        expect(bus.ripples.last.kind, MacTouchRippleKind.leftTap);
        expect(bus.reticleVisible, isFalse);

        // Long press -> move reveals upward-offset reticle (-36px) & auto-clicks on lift.
        sink.cursorMovesTo.clear();
        sink.mouseEvents.clear();
        controller.handlePointerDown(_down(2, const Offset(200, 300), 600));
        await tester.pump(const Duration(milliseconds: 450));
        expect(bus.holdArmed, isTrue);

        controller.handlePointerMove(_move(2, const Offset(215, 300), 1070));
        expect(bus.reticleVisible, isTrue);
        expect(
          sink.cursorMovesTo.last,
          computePrecisionOffsetOrigin(const Offset(200, 300)),
        );

        controller.handlePointerUp(_up(2, const Offset(215, 300), 1100));
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );

        // Reticle auto-fades after brief release delay.
        await tester.pump(const Duration(milliseconds: 260));
        expect(bus.reticleVisible, isFalse);

        // Cursor screen coordinate math matches CursorPaint mapping.
        expect(
          computeRemoteCursorScreenPos(
            cursorX: 100,
            cursorY: 50,
            canvasX: 10,
            canvasY: 20,
            canvasScale: 2.0,
            adjustY: 5,
          ),
          const Offset(210, 125),
        );
      } finally {
        controller.dispose();
        bus.resetAll();
      }
    });
  });
}

class _NoopPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {}

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
