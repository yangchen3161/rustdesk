import 'package:flutter/gestures.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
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
  final List<String> eventLog = [];
  final List<MacHapticType> haptics = [];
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
    eventLog.add('moveTo');
    return true;
  }

  @override
  Future<void> moveCursorByDelta(
    Offset delta, {
    required bool isTouchMode,
  }) async {
    cursorDeltas.add(delta);
    eventLog.add('moveDelta');
  }

  @override
  Future<void> tapMouse(MouseButtons button) async {
    mouseEvents.add(('tap', button));
    eventLog.add('tap:${button.name}');
  }

  @override
  Future<void> mouseDown(MouseButtons button) async {
    mouseEvents.add(('down', button));
    eventLog.add('down:${button.name}');
  }

  @override
  Future<void> mouseUp(MouseButtons button) async {
    mouseEvents.add(('up', button));
    eventLog.add('up:${button.name}');
  }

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
  void triggerHaptic(MacHapticType type) => haptics.add(type);

  @override
  void showStatusHint(String? message, {bool transient = true}) =>
      hints.add(message);

  void clear() {
    cursorMovesTo.clear();
    cursorDeltas.clear();
    mouseEvents.clear();
    eventLog.clear();
    haptics.clear();
    hints.clear();
  }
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

PointerCancelEvent _cancel(int pointer, Offset pos, int ms) =>
    PointerCancelEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

void main() {
  group('Enhanced trackpad long-press drag', () {
    testWidgets(
      'quick single-finger slide moves cursor normally without mouse button events',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.enhancedTrackpad,
          ),
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
          controller.handlePointerMove(_move(1, const Offset(124, 200), 16));
          expect(controller.phase, MacGesturePhase.cursorMoving);
          controller.handlePointerMove(_move(1, const Offset(160, 210), 32));
          controller.handlePointerUp(_up(1, const Offset(160, 210), 48));
          await tester.pump(const Duration(milliseconds: 500));

          expect(sink.mouseEvents, isEmpty);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.cursorDeltas, hasLength(2));
          expect(sink.cursorDeltas.first.dx, greaterThan(20.0));
          await tester.pump(const Duration(milliseconds: 1500));
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );

    testWidgets(
      'long press with small thumb jitter (<12px) triggers pulsed right click only',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.enhancedTrackpad,
            precisionAutoClickOnRelease: true,
          ),
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 150), 0));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(bus.holdArmed, isTrue);
          expect(sink.hints.last, '松手右键 · 拖动左键框选');
          expect(sink.mouseEvents, isEmpty);

          // 9px jitter stays below kPrecisionMoveSlop (12px).
          controller.handlePointerMove(_move(1, const Offset(159, 150), 460));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.mouseEvents, isEmpty);

          controller.handlePointerUp(_up(1, const Offset(159, 150), 470));
          await tester.pump(const Duration(milliseconds: 40));

          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.hints.last, '右键');
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.right), ('up', MouseButtons.right)],
          );
          expect(bus.ripples, hasLength(1));
          expect(bus.ripples.last.kind, MacTouchRippleKind.rightTap);
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );

    testWidgets(
      'long press and drag holds left button without prior tap, accelerates cursor, and ignores precisionAutoClickOnRelease',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        const cfg = MacGestureConfig(
          preset: MacGesturePreset.enhancedTrackpad,
          precisionAutoClickOnRelease: true,
        );
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => cfg,
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 150), 0));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.hints.last, '松手右键 · 拖动左键框选');
          expect(sink.mouseEvents, isEmpty);

          // Small steps under 12px remain armed without pressing left button.
          controller.handlePointerMove(_move(1, const Offset(155, 150), 460));
          controller.handlePointerMove(_move(1, const Offset(160, 150), 470));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas, isEmpty);

          // Crossing 12px from armedPos (total 16px) enters left-button dragging.
          controller.handlePointerMove(_move(1, const Offset(166, 150), 480));
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(bus.holdOrigin, isNull);
          expect(bus.holdArmed, isFalse);
          expect(bus.dragPosition, const Offset(166, 150));
          expect(bus.reticleVisible, isTrue);
          expect(sink.hints.last, '拖拽中');
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          expect(sink.cursorDeltas, hasLength(1));
          // Accelerated gain (>= 0.75 * 1.2 = 0.9), NOT 0.35x precision damping.
          expect(
            sink.cursorDeltas.first.dx,
            greaterThanOrEqualTo(16.0 * 0.75 * cfg.trackpadSensitivity - 0.01),
          );
          expect(sink.cursorDeltas.first.dx, greaterThan(16.0 * 0.35 * 2));

          // Subsequent drag moves stay in dragging with accelerated deltas.
          controller.handlePointerMove(_move(1, const Offset(196, 154), 496));
          controller.handlePointerMove(_move(1, const Offset(226, 160), 512));
          expect(controller.phase, MacGesturePhase.dragging);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          expect(sink.cursorDeltas, hasLength(3));
          expect(
            sink.cursorDeltas[1].dx,
            greaterThanOrEqualTo(30.0 * 0.75 * cfg.trackpadSensitivity - 0.01),
          );
          expect(
            sink.cursorDeltas[2].dx,
            greaterThanOrEqualTo(30.0 * 0.75 * cfg.trackpadSensitivity - 0.01),
          );

          // Lifting sends mouseUp(left) ONCE and never fires precision auto-click.
          controller.handlePointerUp(_up(1, const Offset(226, 160), 530));
          await tester.pump(const Duration(milliseconds: 80));

          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.dragPosition, isNull);
          expect(sink.hints.last, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );
          expect(
            sink.eventLog,
            ['down:left', 'moveDelta', 'moveDelta', 'moveDelta', 'up:left'],
          );

          // Reticle auto-fades cleanly after idle delay.
          await tester.pump(const Duration(milliseconds: 1500));
          expect(bus.reticleVisible, isFalse);
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );

    testWidgets(
      'long-press drag releases left button cleanly on cancel, 2nd finger interruption, and dispose',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        var controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.enhancedTrackpad,
          ),
          feedback: bus,
        );
        try {
          // 1. Interrupted by handlePointerCancel
          controller.handlePointerDown(_down(1, const Offset(120, 120), 0));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(1, const Offset(140, 120), 470));
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.handlePointerCancel(_cancel(1, const Offset(140, 120), 490));
          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.dragPosition, isNull);
          expect(sink.hints.last, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 2. Interrupted by a second finger landing mid-drag
          sink.clear();
          controller.handlePointerDown(_down(2, const Offset(120, 120), 600));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(2, const Offset(145, 120), 1070));
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);

          controller.handlePointerDown(_down(3, const Offset(200, 120), 1085));
          expect(controller.isLeftButtonHeld, isFalse);
          expect(controller.phase, MacGesturePhase.twoFingerUndecided);
          expect(bus.dragPosition, isNull);
          expect(sink.hints.last, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // Lifting both fingers after interruption does not emit stray clicks.
          controller.handlePointerUp(_up(2, const Offset(145, 120), 1400));
          controller.handlePointerUp(_up(3, const Offset(200, 120), 1410));
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 3. Interrupted by dispose() while dragging
          sink.clear();
          controller.handlePointerDown(_down(4, const Offset(120, 120), 1600));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(4, const Offset(145, 120), 2070));
          expect(controller.isLeftButtonHeld, isTrue);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.dispose();
          expect(controller.isLeftButtonHeld, isFalse);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 4. Respects external virtualLeftButtonHeld ownership without premature release
          sink.clear();
          controller = MacTouchGestureController(
            sink: sink,
            configProvider: () => const MacGestureConfig(
              preset: MacGesturePreset.enhancedTrackpad,
            ),
            feedback: bus,
          );
          bus.setVirtualLeftButtonHeld(true);
          controller.handlePointerDown(_down(5, const Offset(100, 100), 2200));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(5, const Offset(140, 100), 2660));
          controller.handlePointerUp(_up(5, const Offset(140, 100), 2680));
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas, isNotEmpty);

          // Even if virtualLeftButtonHeld engages while longPressArmed, never double-down/up
          sink.clear();
          bus.setVirtualLeftButtonHeld(false);
          controller.handlePointerDown(_down(6, const Offset(100, 100), 2800));
          await tester.pump(const Duration(milliseconds: 450));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          bus.setVirtualLeftButtonHeld(true);
          controller.handlePointerMove(_move(6, const Offset(130, 100), 3270));
          controller.handlePointerUp(_up(6, const Offset(130, 100), 3290));
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas, isNotEmpty);

          await tester.pump(const Duration(milliseconds: 1500));
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );

    testWidgets(
      'directTouchScroll preserves 0.35x precision cursor mode on long press and move',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            precisionAutoClickOnRelease: true,
          ),
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.hints.last, '松手右键 · 移动微调光标');

          controller.handlePointerMove(_move(1, const Offset(170, 200), 470));
          expect(controller.phase, MacGesturePhase.precisionCursor);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
          expect(
            sink.cursorMovesTo.last,
            computePrecisionOffsetOrigin(const Offset(150, 200)),
          );
          expect(sink.cursorDeltas.first.dx, closeTo(20.0 * 0.35, 0.01));

          controller.handlePointerMove(_move(1, const Offset(190, 200), 490));
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas.last.dx, closeTo(20.0 * 0.35, 0.01));

          controller.handlePointerUp(_up(1, const Offset(190, 200), 510));
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          await tester.pump(const Duration(milliseconds: 260));
          expect(bus.reticleVisible, isFalse);
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );
  });
}
